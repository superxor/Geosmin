#include "usb_native.h"

#include <IOKit/IOCFPlugIn.h>
#include <IOKit/usb/IOUSBLib.h>
#include <IOKit/usb/USB.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define RAW_DATA_BIT (1u << 31)

typedef struct USBNative USBNative;

typedef struct {
    int found;
    uint8_t config_value;
    uint8_t interface_number;
    uint8_t alt_setting;
    uint8_t clock_id;
    uint8_t ac_interface;
    uint8_t out_endpoint;
    uint16_t max_packet;
} RawAlt;

struct USBNative {
    IOUSBDeviceInterface942 **device;
    IOUSBInterfaceInterface942 **interface;
    io_service_t service;
    uint8_t out_pipe;
    uint8_t alt;
    uint32_t slot_rate;
    uint64_t next_frame;
    int phase;
    CFRunLoopSourceRef source;
};

static void set_err(char *err, size_t len, const char *msg) {
    if (err && len) snprintf(err, len, "%s", msg);
}

static int name_equals(CFTypeRef value, const char *product) {
    if (!value || CFGetTypeID(value) != CFStringGetTypeID() || !product) return 0;
    char name[256];
    return CFStringGetCString((CFStringRef)value, name, sizeof name, kCFStringEncodingUTF8) && strcmp(name, product) == 0;
}

static io_service_t copy_device(const char *product) {
    if (!product || !product[0]) return 0;
    const char *classes[] = {"IOUSBHostDevice", kIOUSBDeviceClassName};
    for (int i = 0; i < 2; i++) {
        io_iterator_t iterator = 0;
        if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(classes[i]), &iterator) != KERN_SUCCESS) continue;
        io_service_t service;
        while ((service = IOIteratorNext(iterator))) {
            io_name_t entry = {0};
            int found = IORegistryEntryGetName(service, entry) == KERN_SUCCESS && strcmp(entry, product) == 0;
            if (!found) {
                CFTypeRef value = IORegistryEntryCreateCFProperty(service, CFSTR(kUSBProductString), kCFAllocatorDefault, 0);
                found = name_equals(value, product);
                if (value) CFRelease(value);
            }
            if (found) {
                IOObjectRelease(iterator);
                return service;
            }
            IOObjectRelease(service);
        }
        IOObjectRelease(iterator);
    }
    return 0;
}

static IOUSBDeviceInterface942 **open_device(io_service_t service, char *err, size_t err_len) {
    IOCFPlugInInterface **plug = NULL;
    SInt32 score = 0;
    IOReturn kr = IOCreatePlugInInterfaceForService(service, kIOUSBDeviceUserClientTypeID, kIOCFPlugInInterfaceID, &plug, &score);
    if (kr || !plug) {
        set_err(err, err_len, "IOCreatePlugInInterfaceForService failed");
        return NULL;
    }
    IOUSBDeviceInterface942 **device = NULL;
    (*plug)->QueryInterface(plug, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID942), (LPVOID *)&device);
    (*plug)->Release(plug);
    if (!device) {
        set_err(err, err_len, "QueryInterface for the USB device failed");
        return NULL;
    }
    kr = (*device)->USBDeviceOpenSeize(device);
    if (kr) kr = (*device)->USBDeviceOpen(device);
    if (kr) {
        snprintf(err, err_len, "USB device is held by macOS (usbaudiod), open failed (%#x)", kr);
        (*device)->Release(device);
        return NULL;
    }
    return device;
}

static void parse_config(const uint8_t *data, int length, RawAlt *raw, char *log, size_t log_len) {
    if (length < 9) return;
    uint8_t config_value = data[5];
    int iface = -1, alt = -1, audio_stream = 0, ac = -1;
    uint8_t clock = 0;
    for (int offset = 0; offset + 1 < length;) {
        int desc_len = data[offset];
        int type = data[offset + 1];
        if (desc_len < 2 || offset + desc_len > length) break;
        if (type == kUSBInterfaceDesc && desc_len >= 9) {
            iface = data[offset + 2];
            alt = data[offset + 3];
            int class = data[offset + 5];
            int subclass = data[offset + 6];
            audio_stream = class == 1 && subclass == 2;
            if (class == 1 && subclass == 1) ac = iface;
        } else if (type == 0x24 && desc_len >= 4 && iface == ac && data[offset + 2] == 0x0A) {
            clock = data[offset + 3];
        } else if (type == 0x24 && audio_stream && desc_len >= 10 && data[offset + 2] == 0x01) {
            uint32_t formats = (uint32_t)data[offset + 6] | ((uint32_t)data[offset + 7] << 8) |
                               ((uint32_t)data[offset + 8] << 16) | ((uint32_t)data[offset + 9] << 24);
            char line[96];
            snprintf(line, sizeof line, "config %u iface %d alt %d formats %#x%s\n", config_value, iface, alt, formats,
                     (formats & RAW_DATA_BIT) ? " RAW_DATA" : "");
            if (log && log_len) strncat(log, line, log_len - strlen(log) - 1);
            if ((formats & RAW_DATA_BIT) && !raw->found) {
                raw->found = 1;
                raw->config_value = config_value;
                raw->interface_number = (uint8_t)iface;
                raw->alt_setting = (uint8_t)alt;
                raw->clock_id = clock;
                raw->ac_interface = ac < 0 ? 0 : (uint8_t)ac;
            }
        } else if (type == kUSBEndpointDesc && desc_len >= 7 && raw->found && iface == raw->interface_number && alt == raw->alt_setting) {
            uint8_t address = data[offset + 2];
            uint8_t attributes = data[offset + 3];
            uint16_t packet = (uint16_t)(data[offset + 4] | (data[offset + 5] << 8)) & 0x07FF;
            if ((attributes & 0x03) == kUSBIsoc && (address & 0x80) == 0 && raw->out_endpoint == 0) {
                raw->out_endpoint = address;
                raw->max_packet = packet;
            }
        }
        offset += desc_len;
    }
}

static int read_descriptors(IOUSBDeviceInterface942 **device, RawAlt *raw, char *log, size_t log_len) {
    UInt8 configs = 0;
    if ((*device)->GetNumberOfConfigurations(device, &configs)) return -1;
    for (UInt8 i = 0; i < configs; i++) {
        IOUSBConfigurationDescriptorPtr desc = NULL;
        if ((*device)->GetConfigurationDescriptorPtr(device, i, &desc) || !desc) continue;
        parse_config((const uint8_t *)desc, USBToHostWord(desc->wTotalLength), raw, log, log_len);
    }
    return raw->found ? 0 : -1;
}

int usb_native_describe(const char *product, char *buf, size_t len) {
    if (buf && len) buf[0] = 0;
    io_service_t service = copy_device(product);
    if (!service) {
        snprintf(buf, len, "%s was not found on USB", product && product[0] ? product : "The selected output");
        return -1;
    }
    char err[256];
    IOUSBDeviceInterface942 **device = open_device(service, err, sizeof err);
    IOObjectRelease(service);
    if (!device) {
        set_err(buf, len, err);
        return -1;
    }
    RawAlt raw = {0};
    read_descriptors(device, &raw, buf, len);
    (*device)->USBDeviceClose(device);
    (*device)->Release(device);
    return raw.found ? 0 : -1;
}

static void isoc_done(void *refcon, IOReturn result, void *arg0) {
    (void)arg0;
    int *slot = refcon;
    slot[0] = result;
    slot[1] = 1;
}

static int set_clock(IOUSBDeviceInterface942 **device, const RawAlt *raw, uint32_t rate, char *err, size_t err_len) {
    uint8_t data[4] = {rate & 0xFF, (rate >> 8) & 0xFF, (rate >> 16) & 0xFF, (rate >> 24) & 0xFF};
    IOUSBDevRequest request = {0};
    request.bmRequestType = USBmakebmRequestType(kUSBOut, kUSBClass, kUSBInterface);
    request.bRequest = 0x01;
    request.wValue = 0x0100;
    request.wIndex = (UInt16)((raw->clock_id << 8) | raw->ac_interface);
    request.wLength = 4;
    request.pData = data;
    IOReturn kr = (*device)->DeviceRequest(device, &request);
    if (kr) {
        snprintf(err, err_len, "setting the USB clock to %u Hz failed (%#x)", rate, kr);
        return -1;
    }
    return 0;
}

static IOUSBInterfaceInterface942 **claim_interface(IOUSBDeviceInterface942 **device, const RawAlt *raw, char *err, size_t err_len) {
    IOUSBFindInterfaceRequest request = {kIOUSBFindInterfaceDontCare, kIOUSBFindInterfaceDontCare, kIOUSBFindInterfaceDontCare, kIOUSBFindInterfaceDontCare};
    io_iterator_t iterator = 0;
    if ((*device)->CreateInterfaceIterator(device, &request, &iterator)) {
        set_err(err, err_len, "CreateInterfaceIterator failed");
        return NULL;
    }
    IOUSBInterfaceInterface942 **found = NULL;
    io_service_t service;
    while ((service = IOIteratorNext(iterator))) {
        IOCFPlugInInterface **plug = NULL;
        SInt32 score = 0;
        if (IOCreatePlugInInterfaceForService(service, kIOUSBInterfaceUserClientTypeID, kIOCFPlugInInterfaceID, &plug, &score) || !plug) {
            IOObjectRelease(service);
            continue;
        }
        IOUSBInterfaceInterface942 **intf = NULL;
        (*plug)->QueryInterface(plug, CFUUIDGetUUIDBytes(kIOUSBInterfaceInterfaceID942), (LPVOID *)&intf);
        (*plug)->Release(plug);
        IOObjectRelease(service);
        if (!intf) continue;
        UInt8 number = 0;
        (*intf)->GetInterfaceNumber(intf, &number);
        if (number != raw->interface_number) {
            (*intf)->Release(intf);
            continue;
        }
        IOReturn kr = (*intf)->USBInterfaceOpenSeize(intf);
        if (kr) kr = (*intf)->USBInterfaceOpen(intf);
        if (kr) {
            snprintf(err, err_len, "USBInterfaceOpenSeize failed (%#x); macOS still owns the DAC", kr);
            (*intf)->Release(intf);
            continue;
        }
        kr = (*intf)->SetAlternateInterface(intf, raw->alt_setting);
        if (kr) {
            snprintf(err, err_len, "SetAlternateInterface(%u) failed (%#x)", raw->alt_setting, kr);
            (*intf)->USBInterfaceClose(intf);
            (*intf)->Release(intf);
            continue;
        }
        found = intf;
        break;
    }
    IOObjectRelease(iterator);
    if (!found && err && !err[0]) set_err(err, err_len, "native-DSD interface was not found after claiming the device");
    return found;
}

int usb_native_open(const char *product, uint32_t slot_rate_hz, void **out, char *err, size_t err_len) {
    if (err && err_len) err[0] = 0;
    io_service_t service = copy_device(product);
    if (!service) {
        snprintf(err, err_len, "needs native USB path: %s was not found on USB", product && product[0] ? product : "the selected output");
        return -1;
    }
    IOUSBDeviceInterface942 **device = open_device(service, err, err_len);
    if (!device) {
        // Ask the USB family to drop usbaudiod and hand the device back. This
        // needs the capture entitlement; when it is refused, say so plainly.
        IOCFPlugInInterface **plug = NULL;
        SInt32 score = 0;
        if (IOCreatePlugInInterfaceForService(service, kIOUSBDeviceUserClientTypeID, kIOCFPlugInInterfaceID, &plug, &score) == 0 && plug) {
            IOUSBDeviceInterface942 **closed = NULL;
            (*plug)->QueryInterface(plug, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID942), (LPVOID *)&closed);
            (*plug)->Release(plug);
            if (closed) {
                (*closed)->USBDeviceReEnumerate(closed, kUSBReEnumerateCaptureDeviceMask);
                (*closed)->Release(closed);
                usleep(400 * 1000);
                device = NULL;
            }
        }
        IOObjectRelease(service);
        service = copy_device(product);
        if (!service) {
            set_err(err, err_len, "needs native USB path: the DAC did not come back after re-enumeration");
            return -1;
        }
        device = open_device(service, err, err_len);
    }
    if (!device) {
        IOObjectRelease(service);
        return -1;
    }

    RawAlt raw = {0};
    char log[512] = {0};
    if (read_descriptors(device, &raw, log, sizeof log)) {
        snprintf(err, err_len, "needs native USB path: no RAW_DATA alternate setting (%s)", log[0] ? log : "no audio descriptors");
        (*device)->USBDeviceClose(device);
        (*device)->Release(device);
        IOObjectRelease(service);
        return -1;
    }
    if ((*device)->SetConfiguration(device, raw.config_value)) {
        set_err(err, err_len, "needs native USB path: SetConfiguration failed");
        (*device)->USBDeviceClose(device);
        (*device)->Release(device);
        IOObjectRelease(service);
        return -1;
    }
    if (set_clock(device, &raw, slot_rate_hz, err, err_len)) {
        (*device)->USBDeviceClose(device);
        (*device)->Release(device);
        IOObjectRelease(service);
        return -1;
    }
    IOUSBInterfaceInterface942 **intf = claim_interface(device, &raw, err, err_len);
    if (!intf) {
        // usbaudiod owns the streaming interface. Re-enumerate and take it in
        // the window before the daemon claims it again.
        (*device)->USBDeviceReEnumerate(device, kUSBReEnumerateCaptureDeviceMask);
        (*device)->USBDeviceClose(device);
        (*device)->Release(device);
        IOObjectRelease(service);
        device = NULL;
        service = 0;
        for (int attempt = 0; attempt < 25 && !intf; attempt++) {
            usleep(20 * 1000);
            service = copy_device(product);
            if (!service) continue;
            device = open_device(service, err, err_len);
            if (!device) {
                IOObjectRelease(service);
                service = 0;
                continue;
            }
            (*device)->SetConfiguration(device, raw.config_value);
            set_clock(device, &raw, slot_rate_hz, err, err_len);
            intf = claim_interface(device, &raw, err, err_len);
            if (!intf) {
                (*device)->USBDeviceClose(device);
                (*device)->Release(device);
                IOObjectRelease(service);
                device = NULL;
                service = 0;
            }
        }
        if (!intf) {
            if (device) {
                (*device)->USBDeviceReEnumerate(device, kUSBReEnumerateReleaseDeviceMask);
                (*device)->USBDeviceClose(device);
                (*device)->Release(device);
                IOObjectRelease(service);
            }
            char why[256];
            snprintf(why, sizeof why, "%s", err[0] ? err : "interface busy");
            snprintf(err, err_len, "needs native USB path: macOS keeps the DAC (%s)", why);
            return -1;
        }
    }

    UInt8 pipes = 0;
    (*intf)->GetNumEndpoints(intf, &pipes);
    uint8_t out_pipe = 0;
    for (UInt8 pipe = 1; pipe <= pipes; pipe++) {
        UInt8 direction = 0, number = 0, transfer = 0, interval = 0;
        UInt16 packet = 0;
        if ((*intf)->GetPipeProperties(intf, pipe, &direction, &number, &transfer, &packet, &interval)) continue;
        if (direction == kUSBOut && transfer == kUSBIsoc) {
            out_pipe = pipe;
            break;
        }
    }
    if (!out_pipe) {
        set_err(err, err_len, "needs native USB path: the RAW_DATA setting has no isochronous OUT pipe");
        (*intf)->USBInterfaceClose(intf);
        (*intf)->Release(intf);
        (*device)->USBDeviceClose(device);
        (*device)->Release(device);
        IOObjectRelease(service);
        return -1;
    }

    USBNative *session = calloc(1, sizeof(USBNative));
    session->device = device;
    session->interface = intf;
    session->service = service;
    session->out_pipe = out_pipe;
    session->alt = raw.alt_setting;
    session->slot_rate = slot_rate_hz;
    // The async source has to live on the thread that writes. That is the
    // decode thread, which has not started yet, so the first write attaches it.
    UInt64 frame = 0;
    AbsoluteTime at;
    (*intf)->GetBusFrameNumber(intf, &frame, &at);
    session->next_frame = frame + 8;
    *out = session;
    return 0;
}

int usb_native_write(void *raw, const uint8_t *frames, uint32_t frame_count) {
    USBNative *session = raw;
    if (!session || !frames || frame_count == 0) return -1;
    if (!session->source) {
        (*session->interface)->CreateInterfaceAsyncEventSource(session->interface, &session->source);
        if (!session->source) return -1;
        CFRunLoopAddSource(CFRunLoopGetCurrent(), session->source, kCFRunLoopDefaultMode);
    }
    const uint32_t bytes_per_usb_frame = 8;
    uint32_t bytes = frame_count * bytes_per_usb_frame;
    // 705600 frames/s * 8 bytes = 5,644,800 bytes/s, so one 1 ms bus frame is
    // 5644.8 bytes. Five bus frames are an exact 28224 bytes.
    const uint32_t pattern[5] = {5645, 5645, 5645, 5644, 5645};
    uint32_t offset = 0;
    while (offset < bytes) {
        IOUSBIsocFrame list[5];
        uint32_t chunk = 0;
        for (int i = 0; i < 5; i++) {
            uint32_t want = pattern[session->phase];
            session->phase = (session->phase + 1) % 5;
            if (chunk + want > bytes - offset) want = bytes - offset - chunk;
            list[i].frStatus = 0;
            list[i].frReqCount = (UInt16)want;
            list[i].frActCount = 0;
            chunk += want;
            if (offset + chunk >= bytes) {
                for (int j = i + 1; j < 5; j++) {
                    list[j].frStatus = 0;
                    list[j].frReqCount = 0;
                    list[j].frActCount = 0;
                }
                break;
            }
        }
        int done[2] = {0, 0};
        IOReturn kr = (*session->interface)->WriteIsochPipeAsync(
            session->interface, session->out_pipe, (void *)(frames + offset), session->next_frame, 5, list, isoc_done, done);
        if (kr) return -1;
        session->next_frame += 5;
        for (int spin = 0; spin < 50 && !done[1]; spin++) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.002, true);
        }
        if (!done[1] || done[0]) return -1;
        offset += chunk;
    }
    return 0;
}

void usb_native_close(void *raw) {
    USBNative *session = raw;
    if (!session) return;
    if (session->interface) {
        if (session->source) CFRelease(session->source);
        (*session->interface)->AbortPipe(session->interface, session->out_pipe);
        (*session->interface)->SetAlternateInterface(session->interface, 0);
        (*session->interface)->USBInterfaceClose(session->interface);
        (*session->interface)->Release(session->interface);
    }
    if (session->device) {
        (*session->device)->USBDeviceReEnumerate(session->device, kUSBReEnumerateReleaseDeviceMask);
        (*session->device)->USBDeviceClose(session->device);
        (*session->device)->Release(session->device);
    }
    if (session->service) IOObjectRelease(session->service);
    free(session);
}
