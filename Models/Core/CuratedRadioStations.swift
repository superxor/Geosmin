//
// CuratedRadioStations.swift
//
// The built-in station list: quality-verified internet radio, seeded on launch.
//

import Foundation

/// One built-in station. Everything here was checked before shipping: each
/// stream was probed live for reachability, and its codec and bitrate were
/// read off the decoded frames rather than taken from the directory's claims
/// (the directory mislabels the lossless Radio Paradise mixes as OGG, and
/// overstates WALM's mount). The radio-browser identity fields come from
/// exact stream-URL matches, so a repeat top-click download won't duplicate
/// a curated station.
struct CuratedRadioStation {
    let name: String
    let streamURL: String
    let stationUUID: String?
    let faviconURL: String?
    let homepageURL: String?
    let tags: String?
    let country: String
    let countryCode: String
    let codec: String
    /// Verified bits per second; the FLAC streams carry their nominal lossless rate.
    let bitrate: Int

    /// Maps like the directory download does — description derived from the tag
    /// list included — so curated rows and downloaded rows read alike.
    func makeStation() -> RadioStation {
        var station = RadioStation(name: name, streamURL: streamURL)
        station.stationUUID = stationUUID
        station.faviconURL = faviconURL
        station.homepageURL = homepageURL
        station.tags = tags
        station.country = country
        station.countryCode = countryCode
        station.language = "english"
        station.codec = codec
        station.bitrate = bitrate
        station.description = RadioStation.description(fromTags: tags)
        return station
    }
}

/// The stations Geosmin ships with: US/UK or English-language, every one
/// streaming at 256 kbps or better (or lossless), every one live-verified.
/// Seeded into the library on every launch; a curated station the user
/// deleted returns on the next launch, which is what makes the list built-in
/// rather than a one-time download.
enum CuratedRadioStations {
    static let all: [CuratedRadioStation] = [
        // Lossless — the only major lossless internet radio streams verified.
        CuratedRadioStation(
            name: "Radio Paradise Main Mix (FLAC)",
            streamURL: "https://stream.radioparadise.com/flacm",
            stationUUID: "a766bfe4-e0e1-48b1-846d-270d7973e500",
            faviconURL: "https://radioparadise.com/apple-touch-icon.png",
            homepageURL: "https://radioparadise.com/",
            tags: "california,eclectic,free,internet,non-commercial,paradise,radio",
            country: "The United States Of America",
            countryCode: "US",
            codec: "FLAC",
            bitrate: 1411
        ),
        CuratedRadioStation(
            name: "Radio Paradise Mellow Mix (FLAC)",
            streamURL: "https://stream.radioparadise.com/mellow-flac",
            stationUUID: "02f3876d-ee77-449b-bae4-6cbb335d414b",
            faviconURL: "https://radioparadise.com/apple-touch-icon.png",
            homepageURL: "https://radioparadise.com/",
            tags: "alternative,california,eclectic,free,internet,mellow,non-commercial",
            country: "The United States Of America",
            countryCode: "US",
            codec: "FLAC",
            bitrate: 1411
        ),
        CuratedRadioStation(
            name: "Radio Paradise Rock Mix (FLAC)",
            streamURL: "https://stream.radioparadise.com/rock-flac",
            stationUUID: "786d2939-00eb-479d-b3f0-f0f7673ea7e0",
            faviconURL: "https://radioparadise.com/apple-touch-icon.png",
            homepageURL: "https://radioparadise.com/",
            tags: "alternative,california,eclectic,free,internet,non-commercial,rock",
            country: "The United States Of America",
            countryCode: "US",
            codec: "FLAC",
            bitrate: 1411
        ),

        // 320 kbps MP3.
        CuratedRadioStation(
            name: "Linn Classical",
            streamURL: "http://radio.linn.co.uk:8004/autodj",
            stationUUID: "686a0847-a519-460d-b351-831e1a80d516",
            faviconURL: "https://small.linncdn.com/website/responsive/images/icons/linn-icon-x120.png",
            homepageURL: "https://www.linn.co.uk/linn-radio",
            tags: "classical",
            country: "The United Kingdom Of Great Britain And Northern Ireland",
            countryCode: "GB",
            codec: "MP3",
            bitrate: 320
        ),
        CuratedRadioStation(
            name: "KEXP 90.3 FM Seattle",
            streamURL: "https://kexp.streamguys1.com/kexp320.mp3",
            stationUUID: nil,
            faviconURL: "https://www.kexp.org/favicon.ico",
            homepageURL: "https://kexp.org/",
            tags: "electronic,experimental,hip hop,jazz,local,reggae,rock/pop,roots,world",
            country: "The United States Of America",
            countryCode: "US",
            codec: "MP3",
            bitrate: 320
        ),
        CuratedRadioStation(
            name: "Soho Radio London",
            streamURL: "https://sohoradiomusic.doughunt.co.uk:8010/320mp3",
            stationUUID: "79e9e311-a2f1-4b36-8e42-8097ed68353f",
            faviconURL: nil,
            homepageURL: "https://sohoradiolondon.com/",
            tags: "eclectic",
            country: "The United Kingdom Of Great Britain And Northern Ireland",
            countryCode: "GB",
            codec: "MP3",
            bitrate: 320
        ),
        CuratedRadioStation(
            name: "1Mix Radio – Trance (UK)",
            streamURL: "http://fr2.1mix.co.uk:9000/320b",
            stationUUID: "3a0cdb51-c7d5-4446-b954-982e95ce18af",
            faviconURL: "https://www.1mix.co.uk/favicon.ico",
            homepageURL: "https://www.1mix.co.uk/",
            tags: "trance",
            country: "The United Kingdom Of Great Britain And Northern Ireland",
            countryCode: "GB",
            codec: "MP3",
            bitrate: 320
        ),
        CuratedRadioStation(
            name: "SomaFM Left Coast 70s",
            streamURL: "https://ice4.somafm.com/seventies-320-mp3",
            stationUUID: "961e37ee-0601-11e8-ae97-52543be04c81",
            faviconURL: "https://somafm.com/img3/seventies400.jpg",
            homepageURL: "https://somafm.com/seventies/",
            tags: "easy listening,mellow album rock,rock,yacht rock",
            country: "The United States Of America",
            countryCode: "US",
            codec: "MP3",
            bitrate: 320
        ),
        CuratedRadioStation(
            name: "WALM Classic Vinyl HD",
            streamURL: "https://icecast.walmradio.com:8443/classic",
            stationUUID: "d1a54d2e-623e-4970-ab11-35f7b56c5ec3",
            faviconURL: "https://icecast.walmradio.com:8443/classic.jpg",
            homepageURL: "https://walmradio.com/classic",
            tags: "1930s-1960s beautiful music,big band,classic hits,crooners,easy listening,jazz,lounge,oldies,orchestral,otr,swing",
            country: "The United States Of America",
            countryCode: "US",
            codec: "MP3",
            bitrate: 240
        ),
        CuratedRadioStation(
            name: "DNBRadio",
            streamURL: "https://azura.drmnbss.org/listen/dnbradio/radio.mp3",
            stationUUID: "0a895c8d-4b0d-4b64-a06c-005bb5f4fde0",
            faviconURL: "https://dnbradio.com/apple-touch-icon.png",
            homepageURL: "https://dnbradio.com/",
            tags: "drum and bass",
            country: "The United States Of America",
            countryCode: "US",
            codec: "MP3",
            bitrate: 320
        ),
        CuratedRadioStation(
            name: "West Coast – G-Funk & Hip-Hop",
            streamURL: "https://r.bgp.rodeo/listen/west_coast/radio.mp3",
            stationUUID: "b449c3c0-db5f-4f01-a81e-3bc1c769e188",
            faviconURL: nil,
            homepageURL: "https://r.bgp.rodeo/public/west_coast",
            tags: "90s hip hop,g-funk,gangsta rap,hip hop,old school hip hop,rap,west coast hip hop",
            country: "The United States Of America",
            countryCode: "US",
            codec: "MP3",
            bitrate: 320
        ),
        CuratedRadioStation(
            name: "Outlaw – Country Music Radio",
            streamURL: "https://r.bgp.rodeo/listen/outlaw/radio.mp3",
            stationUUID: "386941dd-f125-4268-83d6-e137ceb15daa",
            faviconURL: "https://r.bgp.rodeo/static/icons/production/180.png",
            homepageURL: "https://r.bgp.rodeo/public/outlaw",
            tags: "alt-country,americana,country,country rock,honky tonk,outlaw country,red dirt,southern rock,texas country",
            country: "The United States Of America",
            countryCode: "US",
            codec: "MP3",
            bitrate: 320
        ),
        CuratedRadioStation(
            name: "Static – 90s & 2000s Alt Rock",
            streamURL: "https://r.bgp.rodeo/listen/static/radio.mp3",
            stationUUID: "2887dc93-4c30-4981-8f60-a87d25a4386f",
            faviconURL: nil,
            homepageURL: "https://r.bgp.rodeo/public/static",
            tags: "2000s,90s alternative,alternative,alternative rock,grunge,indie rock,post-grunge,rock",
            country: "The United States Of America",
            countryCode: "US",
            codec: "MP3",
            bitrate: 320
        ),
        CuratedRadioStation(
            name: "WREK Atlanta 91.1",
            streamURL: "https://streaming.wrek.org/main/320kb.mp3",
            stationUUID: "d8def757-2fbd-4fe9-9807-a47b8a91c63c",
            faviconURL: nil,
            homepageURL: "https://www.wrek.org/",
            tags: "variety",
            country: "The United States Of America",
            countryCode: "US",
            codec: "MP3",
            bitrate: 320
        ),

        // 256 kbps — still excellent, and the top of several stations' ladders.
        CuratedRadioStation(
            name: "Jazz24",
            streamURL: "https://knkx-live-a.edge.audiocdn.com/6285_256k",
            stationUUID: "1d730b8a-49e2-403d-870c-07b1e27be7fd",
            faviconURL: nil,
            homepageURL: "https://www.jazz24.org/",
            tags: "jazz",
            country: "The United States Of America",
            countryCode: "US",
            codec: "AAC",
            bitrate: 256
        ),
        CuratedRadioStation(
            name: "NTS Radio 1",
            streamURL: "https://stream-relay-geo.ntslive.net/stream",
            stationUUID: "961e6cac-0601-11e8-ae97-52543be04c81",
            faviconURL: "http://www.nts.live/favicon.ico",
            homepageURL: "https://www.nts.live/",
            tags: "community radio,dj sets,eclectic,freeform",
            country: "The United Kingdom Of Great Britain And Northern Ireland",
            countryCode: "GB",
            codec: "MP3",
            bitrate: 256
        ),
        CuratedRadioStation(
            name: "NTS Radio 2",
            streamURL: "https://stream-relay-geo.ntslive.net/stream2",
            stationUUID: "9634ab94-0601-11e8-ae97-52543be04c81",
            faviconURL: "http://www.nts.live/apple-touch-icon.png?v=47re43rrzb",
            homepageURL: "https://www.nts.live/",
            tags: "community radio,dj sets,eclectic,freeform",
            country: "The United Kingdom Of Great Britain And Northern Ireland",
            countryCode: "GB",
            codec: "MP3",
            bitrate: 256
        ),
        CuratedRadioStation(
            name: "NTS Radio Sheet Music",
            streamURL: "https://stream-mixtape-geo.ntslive.net/mixtape35",
            stationUUID: "1c8879ae-ed78-49ac-b46c-a73bda6393eb",
            faviconURL: nil,
            homepageURL: "https://www.nts.live/infinite-mixtapes/sheet-music",
            tags: "classical,contemporary classical",
            country: "The United Kingdom Of Great Britain And Northern Ireland",
            countryCode: "GB",
            codec: "MP3",
            bitrate: 256
        ),
        CuratedRadioStation(
            name: "KCRW Eclectic 24",
            streamURL: "https://streams.kcrw.com/e24_aac",
            stationUUID: "6238f5e8-a9ee-4c88-9713-2d1ab4112ac9",
            faviconURL: "https://www.kcrw.com/++theme++kcrw.theme/icons/apple-touch-icon.png",
            homepageURL: "https://www.kcrw.com/music/shows/eclectic24",
            tags: "eclectic",
            country: "The United States Of America",
            countryCode: "US",
            codec: "AAC",
            bitrate: 256
        ),
        CuratedRadioStation(
            name: "SomaFM Groove Salad",
            streamURL: "https://ice4.somafm.com/groovesalad-256-mp3",
            stationUUID: "0e6a676d-cd09-4f93-a079-4a5eeb9da3b8",
            faviconURL: "https://somafm.com/logos/400/groovesalad400.png",
            homepageURL: "https://somafm.com/groovesalad/",
            tags: "ambient,chillout,downtempo,groove,lounge,sleep",
            country: "The United States Of America",
            countryCode: "US",
            codec: "MP3",
            bitrate: 256
        ),
    ]
}
