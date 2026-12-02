# Account linking

Choose Mainland China or Global, then Connect to open the official community login. After signing in, choose your game role and the profile fields you want to sync. While Sync personal profile is enabled, your game name, # number, UID and awakening date are read-only. Turn sync off to edit them.

Endfield can supply sanity, player ID, # number, awakening date, levels, collection counts and an avatar when available. Arknights supports sanity. Mainland China has been tested with both games; Global still needs live testing.

Click the sanity bar to see its recovery details and refresh controls. Recovery is calculated locally between requests: one point every 7 minutes 12 seconds for Endfield, or every 6 minutes for Arknights. Automatic refresh runs when the account panel or sanity display is visible and the last sample is at least ten minutes old. Manual refresh has a short repeat guard. Spending sanity in-game appears after the next refresh.

Linking is optional. Scoped community credentials stay in macOS Keychain; Disconnect removes the selected region's saved connection. A failed refresh keeps the last displayed data.

## OEM map

OEM shows the live location of the selected Endfield role, or of the first Endfield role when an Arknights role is selected

Live location is off until you turn on Share live location for a game role and confirm. That confirm sends SKPORT's or Skland's map location policy for the role once (it is never resent automatically, and EndfieldHUD cannot withdraw it on your account). OEM remembers which roles you agreed. While sharing is on, OEM is open, the HUD is shown and Recording mode is off, EndfieldHUD reads the role's position every 2 seconds, every 5 seconds while you are not in the game or after a failed read, from the HUD's own clock. While Follow is on, the reads go on at the same pace for 5 minutes after OEM closes (the HUD's close or another module), so OEM opened again within them shows you at once; turning Follow or sharing off, Recording mode, signing out, changing role or region, or quitting ends them at once. Five failed reads in a row stop it until you open OEM or the HUD again. A failed read never shows Sync unavailable; only an expired sign-in asks you to sign in again. Your position stays in memory: it is never saved, logged or added to diagnostics, and closing the HUD (5 minutes later while Follow is on), changing role or region, or disconnecting drops it
