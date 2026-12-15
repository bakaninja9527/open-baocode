# Connect your browser

1. Download `browser-extension.zip` from the same [Open-BaoCode build](https://github.com/bakaninja9527/open-baocode/releases) as the desktop client. During testing use the matching workflow artifact.
2. Extract the archive. Open the browser's extensions page, enable developer mode and choose **Load unpacked**. Select the folder containing `manifest.json`.
3. Start the desktop client. Check the connection in **Settings → Browser** and only share tabs you want the agent to use.

If the extension ID changes when you reinstall it, check the native messaging host registration in Settings. The extension and the installed host must agree on the allowed ID.
