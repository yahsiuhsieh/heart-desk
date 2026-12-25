# HeartDesk

HeartDesk brings Google Health to your Mac’s menu bar. See steps, sleep, resting heart rate, heart rate variability, and today’s heart rate. Select a metric to see its seven-day history.

| Today | Resting heart rate | Sleep |
| :---: | :---: | :---: |
| <img src="docs/images/menu-bar.png" width="260" alt="Today panel with sleep, steps, and heart rate"> | <img src="docs/images/resting-heart-rate.png" width="260" alt="Seven days of resting heart rate"> | <img src="docs/images/sleep.png" width="260" alt="Seven days of sleep duration and the selected night’s stages"> |

Screenshots use sample data.

## Build and run

Use Xcode with the macOS 26 SDK on an Apple Silicon Mac running macOS 26 or later. You need an Apple Developer team that can provision App Groups and a personal Google Account with Google Health set up on your phone.

1. Enable the Google Health API in your Google Cloud project. Create a **Desktop app** OAuth client and add the read-only activity, sleep, health measurements, and settings scopes. Add your account as a test user if the OAuth project is in testing. [Google Health setup](https://developers.google.com/health/setup)
2. Create `Config/GoogleHealth.local.xcconfig` with your signing and OAuth values. Choose a unique bundle identifier and use it for later builds to retain access to saved data.

   ```xcconfig
   HEARTDESK_DEVELOPMENT_TEAM = YOUR_TEAM_ID
   HEARTDESK_BUNDLE_IDENTIFIER = com.example.heartdesk
   GOOGLE_HEALTH_OAUTH_CLIENT_ID = your-client-id.apps.googleusercontent.com
   GOOGLE_HEALTH_OAUTH_CLIENT_SECRET = your-desktop-client-secret
   ```

3. Open `HeartDesk.xcodeproj` and select **HeartDesk → My Mac**. Use automatic signing with a profile that authorizes this Mac and `group.<bundle-identifier>`. Build and run, then choose **Connect Google Health** in Settings. [Apple App Group setup](https://developer.apple.com/documentation/xcode/accessing-app-group-containers)
4. Select the heart icon in the menu bar. Press **Command-comma** to reopen Settings.

Git ignores the local configuration file. HeartDesk reads data directly from Google Health, stores readings on your Mac, and keeps OAuth tokens in the macOS Data Protection Keychain. Settings lets you export readings as JSON or sign out to clear local data.

## Tests

```sh
xcodebuild -project HeartDesk.xcodeproj -scheme HeartDesk \
  -destination 'platform=macOS,arch=arm64' test CODE_SIGNING_ALLOWED=NO
```

Tests use temporary stores and simulated Google Health responses.
