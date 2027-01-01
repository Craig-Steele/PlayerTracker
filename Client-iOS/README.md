# Client-iOS

Native iOS player client for the existing `PlayerTracker` Vapor server.

## Current scope

- M8 identity migration is complete
- connect to an existing PlayerTracker server by URL
- persist server URL, player name, and player session locally
- load campaign, ruleset, encounter state, initiative order, and the current player's characters
- support the initiative roll phase before the first round
- show campaign metadata including icon, round, current turn, and next turn
- create, edit, and delete player-owned characters
- support optional initiative, app-rolled initiative, initiative bonus, decimal initiative values, and auto-skip turn behavior
- edit conditions, including opening linked rule text when available
- adjust character stats and complete turn when it is the player's turn
- use focused stat, condition, initiative, and inventory updates to avoid replacing unrelated character changes from another device
- scan the server QR code with the camera and generate a shareable server QR code from Settings

## Open in Xcode

Open:

- `Client-iOS/PlayerTrackeriOS.xcodeproj`

Then set a signing team for the `PlayerTrackeriOS` target before running on device or simulator.

## Notes

- this remains player-only; referee and display-only views stay in the web client
- connection settings and player session are managed from the app's `Settings` screen
- the app follows the server's active campaign and does not need a multi-campaign picker
- the server settings sheet supports both QR scanning and QR display for quick sharing
- the QR scanner supports pinch-to-zoom
- the app talks to the PlayerTracker HTTP server on port `8080`
- the installed iOS app name is `Tactical Table Top: Initiative`
- `Info.plist` allows HTTP so it can connect to local-network PlayerTracker hosts during development
