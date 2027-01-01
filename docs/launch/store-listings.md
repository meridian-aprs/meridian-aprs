# Store listings

> **Draft.** It describes the app on `main` after v0.24. Check each claim about hardware and iPhone after testing on real devices.

## Both stores

**Name** (30 characters at most)

```text
Meridian APRS
```

**Full description** (4,000 at most)

```text
Meridian is a modern APRS app for amateur radio. See the stations around you on a clear map, message other operators, and beacon your position, by radio or over the internet.

It is free and open source, with no ads, accounts or tracking.

MAP
• Live stations with APRS symbols, tracks and weather reports
• Busy areas are grouped, so the map stays readable
• Filter by type and age
• Save map areas and use them without a connection

MESSAGES
• Messages to single stations, with delivery confirmation and automatic retries
• Groups and bulletins
• Notifications, with replies from the notification itself

BEACONING
• Manual, at a fixed interval, or adapted to your speed and turns
• Continues in the background if you allow it
• Choose which connections it uses

CONNECTIONS
• APRS-IS over the internet
• Radios and TNCs that support KISS over Bluetooth LE
• Radios that support KISS over classic Bluetooth

YOUR DATA
• Messages and settings stay on your device
• Back up to a file and restore it on another device
• No subscription needed for any feature

You need an amateur radio license to transmit or to connect over the internet (APRS-IS), and an APRS-IS passcode to send over the internet. Without a license, you can listen with a radio and a TNC.

What you send over APRS is public: anyone can receive it, and websites archive it.

Made by Eric Pasch, KM4TJO.
```

On the App Store, remove the line about classic Bluetooth, because iPhones don't support it.

**Support email:** support@meridianaprs.com · **Website:** https://www.meridianaprs.com · **Privacy policy:** https://www.meridianaprs.com/privacy/

The App Store also needs the address of a support page. It can be a page on the website that shows the email address.

## Google Play

**Short description** (80 at most)

```text
Modern APRS for ham radio: live map, messaging and beaconing. Free, open source.
```

**Category:** Communication · **Tags:** choose from Google's list in the Play Console

## App Store

**Subtitle** (30 at most)

```text
APRS map and messages for hams
```

**Promotional text** (170 at most, can change without a review)

```text
See the stations around you, message other operators and beacon your position, by radio or over the internet. Free and open source, with maps that also work offline.
```

**Keywords** (100 at most)

```text
ham,radio,amateur,TNC,KISS,packet,beacon,tracker,station,callsign,weather,bluetooth,offline,chat
```

**Category:** Utilities · **Second category:** Navigation

**Note for the reviewer**

```text
This app is for licensed amateur radio operators. To show live stations it connects to APRS-IS, a network run by volunteers for licensed operators, who log in with their government-issued callsign. We cannot give you a login, because a callsign is personal and the network is only for license holders. Without a license, the app needs a radio with a TNC to receive anything.

This video shows the app in use, connected to the network: [link]

You can still open the app, choose "I'm not licensed" during setup, and look at the map, the settings and offline maps. No stations appear. Please do not enter a callsign that is not yours.

Background modes: [explain location, bluetooth-central and voip; see #204]
```

## The video for reviewers

Reviewers have no callsign, so they can't connect, and see a map without stations (ADR-085). Link a video in the App Store
note above, and in Google Play under "App access". Record it on a real phone, without cuts where possible:

1. Setup with a license, without showing the passcode
2. Connecting to APRS-IS, and stations appearing on the map
3. A station's details and track
4. Sending a message and receiving one, between two of your own stations
5. Turning beaconing on, and the notification while the app is in the background. Google asks for a video of this anyway
   (#204)
6. Blocking a station
7. Connecting to a radio over Bluetooth

It shows the operator's callsign and position, so record it somewhere other than at home.

A video may not be enough. Apple usually wants to use an app itself, with a demo account or a demo mode. If it is refused,
a demo mode with made-up stations is the next step.

## Screenshots

Use a demo callsign. Other operators' callsigns and positions are public, but avoid showing a private home up close.

1. The map in a busy area, light theme
2. A station's details with its track
3. A conversation
4. Beaconing settings
5. Offline maps
6. The map, dark theme

Needed for phones and tablets in both stores. Check the current sizes when making them.

## Questions to expect

- **Messages from strangers.** Both age rating forms ask about contact between users. Apple also expects apps with content
  from users to offer a way to block people and report content (guideline 1.2). Meridian can block a station. There is
  nobody to report one to, because APRS has no central operator, so point to the support address.
- **`voip` background mode.** Apple may reject this, because the app makes no calls (ADR-030).
- **"APRS" in the name.** It is a trademark. Check who holds it now and what they allow.
- **Closed test.** A new personal Play account usually needs one, with about 12 testers for 14 days (#203).
