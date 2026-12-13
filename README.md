# FileSpace

FileSpace is a native Android file manager built with Flutter and Dart, with Kotlin platform integrations. The supplied `SolidCX Explorer.html` file is retained as a design reference only; the app does not load HTML or use a WebView.

## Run

From this directory, run `flutter pub get`, then `flutter run` or `flutter build apk`.

The Flutter interface includes Overview, Explorer, Dual Pane, Topology, Settings, cross-storage search, category results, connection setup, and the built-in media viewers. Local shared storage supports browsing, previews, creating folders, renaming, deleting, and copying or moving files and folders. SMB, FTP, FTPS, SFTP, and WebDAV use protocol clients for connecting, browsing, and file operations. SMB share discovery and credentials are handled natively; saved credentials are kept in Android secure storage. SFTP requires host-key fingerprint verification on first connection. FTP has no reliable standard capacity query, and SFTP/WebDAV servers may not expose quota data, so their ring capacity may be unavailable. The Topology screen can scan the connected private IPv4 /24 subnet for responding devices and common service ports; discovery does not connect to shares. Android may ask the user to allow all-files access before local storage can be opened. Root Directory requires a rooted device and an approved `su` request. Cloud folders can be mounted through Android's system folder picker.
