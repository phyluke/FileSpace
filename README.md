# FileSpace

FileSpace is an Android Flutter app that displays the supplied SolidCX Explorer interface in a WebView. The interface layout is kept in `assets/solidcx_explorer.html`; its local storage actions are connected to Android shared storage.

## Run

From this directory, run `flutter pub get`, then `flutter run` or `flutter build apk`.

Local shared storage supports browsing, image preview, creating folders, renaming, deleting, and copying or moving files and folders. SMB, FTP, FTPS, SFTP, and WebDAV connections use real protocol clients for connecting, browsing, and file operations. SMB share discovery and credentials are handled natively; saved passwords and SSH keys are kept in Android secure storage. SFTP requires host-key fingerprint verification on first connection. FTP has no reliable standard capacity query, and SFTP/WebDAV servers may not expose quota data, so their ring capacity may be unavailable. The Topology screen can scan the connected private IPv4 /24 subnet for responding devices and common service ports; discovery does not connect to shares. Android may ask the user to allow all-files access before local storage can be opened. Root Directory requires a rooted device and an approved `su` request. Cloud providers are not connected yet.
