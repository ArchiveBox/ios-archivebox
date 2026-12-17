<div align="center" class="hero" data-platform-group>
<img class="app-icon" src="App/AppIcon.icon/Assets/ArchiveBox.png" width="88" height="88" alt="ArchiveBox app icon">
<p class="eyebrow">YOUR WEB, PRESERVED.</p>
<h1>ArchiveBox.app</h1>
<p class="hero-description">Save the web you want to keep.<br>At home on iPhone, iPad, and Mac.</p>
<p class="actions">
<a class="button primary is-platform-match" data-platform="ios" data-platform-default href="https://testflight.apple.com/join/wUG6DS6z"><img class="button-icon" src="docs/icons/phone.svg" width="18" height="18" alt=""> ArchiveBox for iOS <img class="button-icon" src="docs/icons/app-store.svg" width="18" height="18" alt=""></a>
<a class="button secondary" data-platform="macos" href="https://github.com/ArchiveBox/ios-archivebox/releases/latest/download/ArchiveBox.app.zip"><img class="button-icon" src="docs/icons/apple.svg" width="18" height="18" alt=""> ArchiveBox for macOS <img class="button-icon" src="docs/icons/download.svg" width="18" height="18" alt=""></a>
<a class="button secondary" href="https://github.com/ArchiveBox/ios-archivebox/releases/latest/download/ArchiveBox.Server.app.zip"><img class="button-icon" src="docs/icons/apple.svg" width="18" height="18" alt=""> ArchiveBox Server for macOS <img class="button-icon" src="docs/icons/download.svg" width="18" height="18" alt=""></a>
</p>
<p class="actions other-platforms" aria-label="ArchiveBox for other platforms">
<a class="button platform" data-platform="android" href="https://android.archivebox.io/"><img class="button-icon" src="docs/icons/android.svg" width="16" height="16" alt=""> Android <img class="button-icon" src="docs/icons/download.svg" width="16" height="16" alt=""></a>
<a class="button platform" data-platform="windows" href="https://windows.archivebox.io/"><img class="button-icon" src="docs/icons/windows.svg" width="16" height="16" alt=""> Windows <img class="button-icon" src="docs/icons/download.svg" width="16" height="16" alt=""></a>
<a class="button platform" data-platform="linux" href="https://linux.archivebox.io/"><img class="button-icon" src="docs/icons/linux.svg" width="16" height="16" alt=""> Linux <img class="button-icon" src="docs/icons/download.svg" width="16" height="16" alt=""></a>
<a class="button platform" href="https://archivebox.io/#install-compose"><img class="button-icon" src="docs/icons/docker.svg" width="16" height="16" alt=""> Docker <img class="button-icon" src="docs/icons/download.svg" width="16" height="16" alt=""></a>
</p>
<p class="platforms">iOS 26+ · iPadOS 26+ · macOS 26+ · Free &amp; open source</p>
<p class="hero-links"><a href="#get-started">Get started</a> &nbsp; · &nbsp; <a href="#your-server-your-choice">Run a server on your Mac</a> &nbsp; · &nbsp; <a href="https://github.com/ArchiveBox/ios-archivebox/issues">Feedback</a></p>
</div>

<p class="hero-screenshot" align="center"><img src="docs/screenshots/library-mac.png" width="1080" alt="ArchiveBox.app on macOS, showing saved snapshots and the Collection and Admin sidebar"></p>

**[ArchiveBox](https://github.com/ArchiveBox/ArchiveBox) saves copies of websites so you can revisit them after they change or disappear.** ArchiveBox.app brings your archive to your Apple devices. Share a link, browse saved pages, and manage your collection from one native app.

- 📥 **Save from other apps** with the iPhone, iPad, and Mac share sheet.
- 🏛️ **Browse your archive** with snapshots, search, tags, and saved output formats.
- 🧭 **Collect from Safari, Chrome, Firefox, Brave, and other browsers** using the included browser extension.
- 👤 **Save pages that require a login** using personas.
- 🔑 **Connect to your own server** with a URL and API key.

## Get started

1. **Install ArchiveBox.app.** [Join TestFlight](https://testflight.apple.com/join/wUG6DS6z) on iPhone, iPad, or Mac, or find the Mac app on [GitHub Releases](https://github.com/ArchiveBox/ios-archivebox/releases).
2. **Choose a home for your archive.** On iOS or iPadOS 27+, choose **This iPhone** or **This iPad** (beta) to download ArchiveBox (984 MB) and create a local administrator password. Keep the app open while archiving. On Mac, choose **This Mac**. Choose **Remote server** to find a nearby server or enter its address in **Connection Settings**.
3. **Sign in.** Local setup on iPhone and iPad signs you in automatically. To connect to a Mac, scan the connection QR in the Mac server's **Network access** settings with your iPhone Camera to fill the server address. Use **Get Key** to sign in, or explicitly reveal the server's admin QR to connect your own phone with your admin account.
4. **Save your first link.** Choose **Share → ArchiveBox** from any app that shares URLs.

<p class="caption">Beta · Requires ArchiveBox 0.9.x or later · Mac downloads require Apple Silicon.</p>

<div class="device-pair" align="center">
<a href="docs/screenshots/home-iphone.png"><img src="docs/screenshots/home-iphone.png" width="300" loading="lazy" alt="ArchiveBox on iPhone: Add URLs, AI Agent, collection and admin screens, with a connected server"></a>
</div>

<div class="feature" markdown="1">

## Share it. Keep it.


- Open a link in Safari, Chrome, Firefox, Brave, Mail, Messages, or another app.
- Tap the **Share** button and choose **ArchiveBox**.
- Add tags to keep your collection organized.
- Find the result in **Snapshots** after the server finishes archiving.

Choose a **Default Persona** in **Add URLs** for pages that require a login.

Your server must be reachable to save new links.

<details markdown="1">
<summary>Can’t see ArchiveBox in the share sheet?</summary>

- **iPhone / iPad:** open the share sheet’s app row, choose **More**, then **Edit** to add ArchiveBox to your favorites.
- **Mac:** enable ArchiveBox in **System Settings → General → Login Items & Extensions → Extensions → Sharing**.

</details>

</div>

<h2 id="your-server-your-choice">How ArchiveBox works</h2>

**To use ArchiveBox, you need a server.** The server is the computer that runs the archiving engine and stores your collection. It can be your Mac, another computer you run, or a server you have access to.

The iPhone, iPad, Mac, and [Android](https://android.archivebox.io/) apps, the [browser extension](https://extension.archivebox.io/), and the web UI at your server’s address all give you access to the same collection. Send a URL from your phone, then find the saved page and manage your collection on your Mac or in a browser.

**Run your own server** on [macOS](https://github.com/ArchiveBox/ios-archivebox/releases/latest/download/ArchiveBox.Server.app.zip) (Apple Silicon, macOS 26+), [Windows](https://windows.archivebox.io/), [Linux](https://archivebox.io/#install-apt), or with [Docker](https://archivebox.io/#install-compose). If you already have access to a server, enter its address in **Connection Settings**.

<div class="server-download-heading">
<h3 id="archivebox-serverapp"><a class="button server-download" href="https://github.com/ArchiveBox/ios-archivebox/releases/latest/download/ArchiveBox.Server.app.zip"><img class="button-icon" src="docs/icons/apple.svg" width="20" height="20" alt=""> <span>ArchiveBox Server.app</span> <img class="button-icon" src="docs/icons/download.svg" width="20" height="20" alt=""></a></h3>
<p>Share a single ArchiveBox instance across multiple users and devices.</p>
</div>

**A home for your archive, right on your Mac.** The optional companion runs quietly in the menu bar and keeps archiving when you close the client app.

- 🟢 **See what’s running:** server status, active downloads, CPU, and memory.
- 🗂️ **Choose where your archive lives** and open its files in Finder.
- 👥 **Create an administrator** and manage users from Settings.
- ⏯️ **Pause and resume archiving** from the menu bar.
- 🖥️ **Open the archive, watch activity, or use the built-in terminal.**

1. On Mac, open **ArchiveBox.app → Connection Settings → Run Server Locally**.
2. Download and open **ArchiveBox Server.app**, then create your first administrator in its Settings.
3. Return to the client and use **Get Key** to finish connecting.

Your saved archive stays on your Mac when you quit either app.

<details markdown="1">
<summary>Connect from your iPhone, iPad, or another Mac</summary>

- Use a server address reachable from that device, over your network or VPN.
- To access your Mac’s server from other devices, follow the [ArchiveBox networking guide](https://github.com/ArchiveBox/ArchiveBox/wiki/Configuration).
- The Mac running your server must be awake and reachable to receive new links.

</details>

<div class="feature" markdown="1">

## Save from your browser, too

<p class="phone-screenshot" align="right"><a href="docs/screenshots/extension-popup.png?v=3"><img src="docs/screenshots/extension-popup.png?v=3" width="280" loading="lazy" alt="ArchiveBox browser extension with a saved page and capture options"></a></p>

**Collect from Safari, Chrome, Firefox, Brave, and Edge with the ArchiveBox browser extension.**

- Save pages from your browser’s toolbar.
- Import bookmarks where supported.
- Save pages that require a login using browser personas.

<p class="browser-links"><a href="https://extension.archivebox.io">Safari / iOS</a> &nbsp; · &nbsp; <a href="https://chrome.google.com/webstore/detail/habonpimjphpdnmcfkaockjnffodikoj">Chrome / Brave</a> &nbsp; · &nbsp; <a href="https://addons.mozilla.org/firefox/addon/archivebox-exporter/">Firefox</a> &nbsp; · &nbsp; <a href="https://microsoftedge.microsoft.com/addons/detail/archivebox/dmlljpjhnfjgchbkcgheebcffocgooeh">Edge</a></p>

</div>

## Help & feedback

- 📖 [ArchiveBox documentation](https://github.com/ArchiveBox/ArchiveBox/wiki) — setup, archiving, and managing your collection.
- 💬 [Community forum](https://zulip.archivebox.io) — ask questions and share what you’re building.
- 🐛 [Report an app bug](https://github.com/ArchiveBox/ios-archivebox/issues) — include your device, OS version, and what happened.

<details id="privacy-and-license" markdown="1">
<summary><strong>Privacy &amp; license</strong></summary>

### Privacy

- The native apps contain no analytics or tracking SDKs and require no developer-operated cloud account.
- Shared URLs are sent to the ArchiveBox server you configure. That server’s administrator controls storage, access, and retention.
- The app stores connection credentials in device-only Keychain. Shared URLs stay in memory during submission; the native share sheet keeps no URL history or offline queue. It remembers the two most recently saved tag names per server on this device.
- Native search and opened-page metadata can appear in the device's Spotlight index. Handoff shares the open page's title and credential-free link with your other Apple devices. Archive contents are not publicly indexed.
- Embedded server pages use a browser session in memory. Your server and the pages you open may have their own privacy policies.
- The browser extension for Safari, Chrome, Firefox, Brave, and Edge has its own local storage and optional cookie syncing. Review its [settings and documentation](https://github.com/ArchiveBox/archivebox-browser-extension) before enabling those features.
- The server contacts websites you ask it to archive and any external services enabled in its configuration. Review [ArchiveBox privacy and security settings](https://github.com/ArchiveBox/ArchiveBox/wiki/Security-Overview), including submission to Archive.org.
- Downloads, updates, and TestFlight use GitHub’s and Apple’s services and are subject to their policies.
- For privacy questions, use the [ArchiveBox contact information](https://archivebox.io) or [community forum](https://zulip.archivebox.io). Don’t include passwords or API keys in public reports.

### License

Free and open source under the [MIT License](https://github.com/ArchiveBox/ios-archivebox/blob/main/LICENSE). Copyright (c) 2026 ArchiveBox contributors. See [branding credits](https://github.com/ArchiveBox/ios-archivebox/blob/main/docs/BRANDING.md), [browser icon credits](https://github.com/ArchiveBox/ios-archivebox/blob/main/App/Assets.xcassets/Browser-Icons-LICENSE.txt), the [Public Suffix List license](https://github.com/ArchiveBox/ios-archivebox/blob/main/Sources/ArchiveBoxCore/Resources/public_suffix_list.dat), and the [bundled extension license](https://github.com/ArchiveBox/ios-archivebox/blob/main/SafariWebExtension/UPSTREAM-LICENSE). Website button icons are from [Font Awesome Free](https://fontawesome.com), used under [CC BY 4.0](https://github.com/ArchiveBox/ios-archivebox/blob/main/docs/icons/LICENSE.txt). The companion’s bundled components retain their upstream licenses.

</details>

<details id="development" markdown="1">
<summary><strong>Build from source &amp; contribute</strong></summary>

Requires Xcode 27+, Node.js 22+, and pnpm 10.33.2. See the [developer guide](https://github.com/ArchiveBox/ios-archivebox/blob/main/docs/DEVELOPMENT.md) for signing, platform targets, and verification.

```sh
git clone https://github.com/ArchiveBox/ios-archivebox.git
cd ios-archivebox
node scripts/prepare-safari.mjs
swift test
open ArchiveBox.xcodeproj
```

- Select **ArchiveBox** for iPhone/iPad or **ArchiveBoxMac** for Mac, then choose your development team.
- Build the optional companion with `bash ServerApp/prepare.sh` followed by `bash ServerApp/build.sh` (large downloads). See the [server build guide](https://github.com/ArchiveBox/ios-archivebox/blob/main/ServerApp/README.md).
- [Release instructions](https://github.com/ArchiveBox/ios-archivebox/blob/main/docs/RELEASES.md) · [TestFlight setup](https://github.com/ArchiveBox/ios-archivebox/blob/main/docs/TESTFLIGHT.md) · [Website editing](https://github.com/ArchiveBox/ios-archivebox/blob/main/docs/site/README.md)
- Please [open an issue](https://github.com/ArchiveBox/ios-archivebox/issues) to discuss substantial changes before starting a PR.

</details>

---

## More from ArchiveBox

- [**ArchiveBox**](https://github.com/ArchiveBox/ArchiveBox) — the self-hosted server, web UI, and CLI.
- [**Browser Extension**](https://github.com/ArchiveBox/archivebox-browser-extension) — collect URLs and browser captures in Safari, Chrome, Brave, Firefox, and Edge.
- [**abx-dl**](https://github.com/ArchiveBox/abx-dl) — standalone command-line web archiving.
- [**abx-plugins**](https://github.com/ArchiveBox/abx-plugins) — archiving plugins and output formats.
- [**abxpkg**](https://github.com/ArchiveBox/abxpkg) — install and manage archiving tools.

<p align="center" class="closing"><a href="https://archivebox.io">ArchiveBox.io</a> &nbsp; · &nbsp; <a href="https://github.com/ArchiveBox">GitHub</a> &nbsp; · &nbsp; <a href="https://github.com/sponsors/pirate">Support the project ♡</a><br><sub>Your data. Your devices. Your archive.</sub></p>
