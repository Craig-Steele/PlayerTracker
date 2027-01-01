# Client-Android

Native Android player client for the PlayerTracker Vapor server, built with Jetpack Compose and modern Android architecture.

## Current scope

- **Player sessions:** Join and restore the server's cookie-backed player session. The token is persisted locally and sent with API requests.
- **Character management:** Create and edit characters, adjust stats, conditions, and initiative, and delete characters. Players can claim and release available characters.
- **Encounter flow:** View initiative order, roll initiative during the roll phase, complete the active turn, and use referee controls to start, force-start, suspend, resume, or reset encounters.
- **Inventory:** Edit item quantities incrementally, send inventory items to party treasure, and claim treasure for a character.
- **Adaptive layout:** Supports portrait and landscape layouts for phones and tablets.
- **Health status:** Shows color-coded health summaries while respecting character stat visibility.
- **Jetpack Compose:** Uses Material 3, Retrofit, Kotlinx Serialization, and DataStore preferences.

## Requirements

- Android Studio (Ladybug or newer recommended)
- Android SDK Platform 35
- Gradle 8.x+

## Local server URLs

Use one of these depending on where the server is running:

- **Android emulator** talking to the Mac host: `http://10.0.2.2:8080`
- **Physical device** on the same Wi-Fi: `http://<mac-lan-ip>:8080`

Run the server from the repository root with:

```bash
swift run
```

## Implementation Details

- **MainScreen.kt:** Contains the primary UI logic, including the adaptive layout and the `HealthBadge` logic synced with iOS.
- **Models.kt:** DTOs that match the Vapor server's API structure.
- **PlayerAppViewModel.kt:** Manages the state and networking for the app.
