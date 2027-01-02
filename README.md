# Gluon

English | [日本語](README.ja.md)

Gluon is a prototype password vault that aims to replace 1Password. The name is provisional.

**This is a trial version. Only put in secrets that you can replace:** ones that you could issue again if they leaked or were lost. Keep a copy of the same secrets in 1Password too. No expert has reviewed the cryptography yet. Wait for that review before you add the important secrets you use every day.

The storage format is now fixed as version 1. Later versions will be able to read the vaults, backups and recovery codes you make from now on ([docs/adr/0005](docs/adr/0005-lasting-format.md)). Anything made with the earlier trial format (version 0) was only meant for dummy data and cannot be opened. The files are not deleted, so start again with an empty vault.

The Mac app, `vlt` and the Chrome extension follow the language of your Mac or of Chrome: Japanese, or English for every other language. The documents under `docs/` are in Japanese for now, except the [cryptographic review brief](docs/crypto-review.md).

## Try it

`vlt-dev` is a development tool that opens the vault file directly. It is not the `vlt` that comes with the Mac app, and it does not work with Gluon's own vault. Only put dummy data in it. It is also the only tool that makes you type your recovery code back in.

```bash
cargo run -p vlt-dev -- --dir ./demo init
```

```bash
cargo run -p vlt-dev -- --dir ./demo add test
```

```bash
cargo run -p vlt-dev -- --dir ./demo show test
```

You can also make a recovery code (a spare key) and a backup.

```bash
cargo run -p vlt-dev -- --dir ./demo recovery
```

```bash
cargo run -p vlt-dev -- --dir ./demo backup ./demo/backup.vlt
```

Each time a command ends, the keys are cleared from memory and the vault is locked again.

## Mac app

The app has six parts: the window, Gluon’s background helper, which holds the vault, an extension that fills in Safari and other apps, one that fills in cards and saves passwords in Safari, a small program for Chrome, and the `vlt` command. It can create, unlock (also with Touch ID), search, add, edit and delete. It handles one-time codes, recovery codes, backups, restoring, key replacement, importing a 1Password export (.1pux), filling in Safari and Chrome, passkeys, signing Git commits, and use from the terminal and by AI (`vlt`). A version signed for development has been tried on one Mac, with dummy secrets only. **Not yet tried on a real Mac: what happens after the Mac restarts, restoring from a backup, importing from 1Password, signing Git commits, and `vlt http`.** You need Xcode, XcodeGen and an Apple developer account.

```bash
DEVELOPMENT_TEAM=YOUR_TEAM_ID apple/install.sh
```

This builds and checks the app, puts it in the Applications folder and opens it. The first time you sign on a Mac, add `-allowProvisioningUpdates build` at the end (this connects to Apple). To build without installing, use `apple/build.sh`.

Getting started takes two pages.

1. Choose a master password. You type it only once. Its strength is shown as you type.
2. Save your recovery code to a file. You can also go on with **Later**.

An empty vault then opens. Safari, Chrome, your first item and moving from another app are in the **First Steps** list, and you can do them in any order. You can hide the list. A page about permission comes first only when macOS is blocking Gluon’s background helper.

Use the same command to update to a new version. (The real signed app has been updated twice on a Mac, and the items were still there.)

- Once the build is finished, the command quits Gluon's window, locks the vault, stops the background helper and swaps everything at once. Save anything you are typing in the window first.
- If something fails on the way, if you stop it with Ctrl-C, or if the new version does not work, it goes back to the previous version.
- If the swap was cut short by a forced quit or a power failure, the next run of the same command first checks that the version in place works. If it does not, the command puts back the previous version it had kept, and ends. It does the same if the new version's background helper would not stop and the previous version could not be put back right away. Restart the Mac, then run the command again.
- It does not touch the vault, the record in the keychain or the login items. After the update, open the vault with your master password.
- If your current vault is in the trial format (version 0), it tells you and stops before changing anything. To go ahead, add `--leave-trial-vault`. The vault file stays, but the new version cannot open it.
- If another app, or a Gluon signed by a different team, is in the same place, it does nothing.
- A development signature expires (after about a year at most). After that, Gluon will not open. The date is in Settings (⌘,) under **General**. From 30 days before, the window and the padlock in the menu bar also remind you. Run the same command to install it again.

The unsigned version is for tests. It opens, but you cannot use a vault with it.

The steps for checking the signed version on a real Mac are in [docs/tryout.md](docs/tryout.md) (in Japanese).

Everything above is the development build (Gluon Dev), for trying things out on your own Mac. The build for daily use (Gluon), on the Mac, iPhone and Android, is a separate app. How to make it, and how to move a vault to it, is in [docs/release.md](docs/release.md) (in Japanese). It has not been released yet.

```bash
apple/build.sh build test
```

To compare the screens as pictures, have the tests draw them. The app does not open.

```bash
TEST_RUNNER_GLUON_PICTURES=/tmp/gluon-pictures apple/build.sh test -only-testing:GluonTests/Pictures
```

- The vault stays open when you close the window, and even when you quit Gluon. To close the vault, choose **Lock** (⌘L).
- ⇧⌥Space opens a small search from any app. Find an item, press ↩ to copy, and you are back where you were. You can change the keys in Settings (⌘,) under **General**, also to ⇧⌘Space as in 1Password.
- **All Items**, above the list, narrows it to favorites, a kind, a tag, **Needs Attention**, the archive or the trash. You can also sort it there by name, date added or date changed. **Needs Attention** shows passwords that are easy to guess or used twice, and sites on http. This is worked out on your Mac. **Could Use One-Time Codes** shows items whose site takes such codes although none is saved yet.
- **Gluon can also look for leaked passwords. This is off at first.** Turn it on in Settings (⌘,) under **General**, and once a day Gluon asks the service Have I Been Pwned on the internet. Only the first five digits of a password’s fingerprint (SHA-1) are sent, never a password, a site or a user name ([docs/adr/0013](docs/adr/0013-leaked-passwords.md), in Japanese). On a phone, turn it on in the menu above the items.
- When you change a password, the earlier ones stay at the bottom of the item's page under **What Was There Before**, up to the latest 20, in case the site did not take the new one. Earlier user names, notes and extra fields stay there in the same way. You can delete them all at once.
- An item that you delete goes to the trash first, and you can put it back. **After 30 days it is deleted for good, the next time the vault opens.** Nothing in the trash is used by AutoFill or `vlt`, and the people you share it with do not see it.
- Gluon makes passwords of characters or of six words. A password that it made stays for 30 days even if you never save it, up to the latest 50. Find them in the **Vault** menu under **Passwords That Were Made…**. Those made on a page in a browser stay too, if the vault is open.
- The button beside a password shows it in large type, with a number under each character, for typing it into a TV.
- To skip Touch ID each time you show or copy something, turn off **Ask each time before showing or copying** in Settings under **Locking**. It is on at first. While it is off, anyone who sits down at your Mac with the vault open can read everything in it. Changes, AutoFill and the terminal still ask.
- Credit cards and addresses have item types of their own, and a 1PUX file of 1Password is imported into them. **Once you add or change any item with this version, an earlier Gluon can no longer open that vault,** so update your other synced devices first.
- **You can keep files with an item**, such as a certificate or a scan of a passport: choose **Add a File…** on its page. One file can have up to 10 MB, and all files of the vault together up to 50 MB. They are encrypted, synced and backed up with the item, but people you share the item with do not get them. A 1PUX file of 1Password brings its files along. What you save outside the vault is not encrypted there.
- **You can have several vaults**, such as one for work and a personal one: choose **New Vault…** in the menu above the list, and **Move to Another Vault…** in the menu of an item. They all open with the same password. If you use Gluon on other devices, update all of them before you make the first vault. In Settings under **General**, you choose from which vaults this Mac fills in.
- **You can share a vault with your team**: show it, and choose **Share “…”…** in the same menu. The people you add get all that is in it and what you add later, and you choose whether they can only read it or also change it. Your first vault cannot be shared, and files do not go along. Everybody needs this version of Gluon on all their devices. Until experts have checked the encryption, share only made-up passwords ([docs/adr/0018](docs/adr/0018-shared-vaults.md), in Japanese).
- You can still read an item in the archive, but AutoFill, `vlt` and Git signing no longer use it.
- The padlock in the menu bar shows whether the vault is open. You can also lock it from there. It never shows item names.
- Select one item and press ↩ to copy its password. Switch to another app and back, then press ↩ again to copy its one-time code.
- Every time you show, copy, edit or delete a secret, Touch ID or your Mac password confirms that it is you. Read the site and item name in the message before you allow it.
- Touch ID can open the vault only after you have opened it with your master password. The first time it locks after you create or restore a vault, you type the password once. You also need the password again after the Mac restarts, after 14 days, after five failed attempts, or when the enrolled fingerprints change. A build made with `PASSKEY` can also be opened with a passkey of yours instead of the password (a prototype, not yet tried on a real Mac; see [docs/adr/0016](docs/adr/0016-passkey.md), in Japanese).
- If Touch ID is only unavailable for a while (with the lid closed, for example), it can open the vault again once it is back.
- The vault locks by itself on sleep, on screen lock, when you switch users, after 10 minutes without use, or 8 hours after you last confirmed that it is you. You can set the time without use to 1 to 10 minutes in Settings (⌘,). You are asked to confirm that it is you only when you make it longer or turn Touch ID back on.
- A copied secret is cleared after 60 seconds or when the vault locks. It is not sent to your other devices.
- If the record kept outside the vault is missing or damaged, or the vault has been put back to an older state, Gluon does not open the vault as it is. You can check what is inside, then move it to a vault in which every key is new.
- You can import passwords that another app exported: CSV files of Chrome, Apple’s Passwords (Safari), Bitwarden, 1Password and Firefox, and 1PUX files of 1Password. You choose the items yourself. None are selected at first. The list marks items whose site and user name are already in Gluon. If you import one of those, you have both, and nothing is overwritten. It also tells you which rows of a CSV file cannot be read. The exported file is not encrypted, and Gluon does not delete it, so delete it yourself afterwards. Do not import everything while this is a trial version.
- Longer jobs (recovery code, key replacement, restoring and so on) use the whole window and go one step at a time. Every step tells you what happens if you stop there.
- If you forget your password, you can restore from a backup or start again with an empty vault. Neither deletes the original vault file.
- If one item is damaged, you can still use the others. A damaged item can only be deleted. Before a move, Gluon tells you how many items it cannot read.

### Filling in browsers

Passwords and passkeys have been tried on a real Mac in Safari and in an everyday Chrome. One-time codes have been tried only in Chrome. **Only a test page and a few sites have been tried.** On pages on this Mac itself (`localhost`), Safari shows no suggestions under the field. We do not know why.

- Gluon can fill in the username, password and one-time code of a login item, and only when the item's site matches the page. Cards and addresses belong to no site, so for those the message always names the site they go to. `http` pages work only on this Mac itself (such as `localhost`).
- Each time, Gluon’s background helper confirms with Touch ID or your Mac password. Read the site and item name in the message before you allow it.
- Even when the vault is locked, you can open it and fill in if Touch ID is available. The window then also shows the vault as open. It stays open even if you do not fill anything in, so lock it if you do not need it.
- You can also create passkeys and sign in with them. Safari and Chrome both use the same macOS setting. Chrome asks macOS, and macOS calls Gluon. Creating a passkey and signing in with it have been tried on a real Mac in both browsers, on a test page. Gluon shows the site and username and confirms every time. When the vault is locked, it asks twice: once to open it and once to use the passkey.
- A new passkey always goes into a new item. Existing items are not changed. If you register again on the same site, Gluon makes a new item with a new key. The earlier item stays, so delete it if you do not need it. To tell them apart, the new item's name gets a number, such as `example.com 2`. Only when the reply to a registration did not arrive does Gluon hand over the same passkey again, within 5 minutes and if it has never been used. The item's page shows the site and username.
- Usernames can be suggested under the login fields in Safari and other apps. To do this, Gluon **gives macOS the site's address, the username and a number that identifies the item (for a passkey, its own number too).** macOS keeps these outside the vault, and they stay when the vault locks. Passwords, codes and item names are not given. This is on at first. If you turn it off in Settings under **Browsers**, everything that was given is deleted. That cannot be done while Gluon is turned off in the Mac's settings, so it is deleted when you turn Gluon back on there and open it. Gluon’s background helper still confirms every time you choose a suggestion.
- In Chrome, press the button that appears near the field, or press ⌥↓ (Option and the down arrow) while you are in the field. It also works when the username and password are on separate pages, when a code is split into one box per digit, and in embedded frames. If the frame is from another site, the confirmation names both sites.
- In Chrome and Safari, Gluon also fills in cards and addresses. Press **Fill card** or **Fill address** near the field, and one confirmation fills in the fields you can see. What you typed yourself stays. The page is not told whether you have a card before you allow it. It also works where a payment service embeds the card fields in the page. The confirmation then names both the shop and the payment service. In Safari, turn on the extension described in the setup steps below. This has only been checked by automated tests, not with a real payment service.
- In Chrome, you can also search from the toolbar button. It opens the search window of Gluon on the Mac, with the items that fit the page first. Press Return to fill the item in, or copy a part of it. An item for another site can only be copied. Filling works in the login fields of the page itself, not in embedded frames. The extension is not told which items there are. To see the button all the time, pin Gluon in Chrome's puzzle-piece menu. This has only been checked by automated tests.
- To stop the buttons on one site, right-click the toolbar button there and choose **Show or hide buttons on this site**. The toolbar button and ⌥↓ still work.
- In Chrome and Safari, when you log in with a password that you typed yourself, a **Save in Gluon** button appears at the top right of the page. Pressing it makes a new item, or replaces the password of the item with the same username. Gluon’s background helper says which of the two it is and confirms first. The replaced password stays in the item. The button goes away after a minute, or when you press ✕ or Esc.
- In fields for a new password, **Create a password** appears in Chrome and Safari. It fills in a strong password and offers to save it. It is not in the vault until you save it, so do that before you close the tab.
- **Saving and creating passwords in Safari has not been tried on a real Mac yet**, only in a test browser that stands in for Safari.

To set it up, go to Settings (⌘,) and open **Browsers**.

- Safari: press **Open macOS Settings** and turn on Gluon Dev. This covers both passwords and passkeys.
  - To fill in cards and addresses, and to save and create passwords there too, press **Open Safari’s Settings** and turn on the Gluon Dev extension. Safari asks on which sites it may work. This extension does not fill in passwords: macOS does that.
- Chrome: the extension comes inside Gluon. Follow the three steps on the screen to load it into Chrome, then press **Register**. Leave Chrome's Developer mode on.
  - After you update Gluon, press reload on Chrome's extensions page, and reload any pages that were open. If the extension's version has changed and you have not done this, a message says so in place of the button. Version 0.1.0 of the extension does not report its version, so with it you see neither the message nor the button.
  - An extension loaded from a source folder keeps using that folder even after a reload, so do step 2 again.
  - You can see what will be written, and where, before you press the button. Only one file is written, and **Remove Registration** undoes it. See [chrome/README.md](chrome/README.md) (in Japanese) for details.

### Signing Git commits

This marks a commit as made by the owner of a key. Within limits that you allow in advance (an automatic rule), Gluon signs without asking for your finger, so an AI's work does not stop. This has only been checked by automated tests.

1. From the menu at the top right of the window (…), choose **Make an SSH Key for Git…** and make a key.
2. On the key's page, press **Allow Git Signatures…**.
3. Press **How to Set Up Git…** to see the same commands as below with your public key filled in. Copy them and run them yourself. Gluon does not change your Git settings.

- A rule has a name and a number of uses per hour (120 is suggested at first). When you create or change one, Gluon shows all of it and confirms that it is you.
- A key without a rule cannot be used, and Gluon does not reveal that it exists. While the vault is locked, requests are refused at once.
- **A rule ends 30 days after you allowed it.** From 7 days before that, the item is listed under **Needs Attention**. Press **Renew…** on the item's page and confirm that it is you, and the rule works for another 30 days. A rule allowed before rules had an end keeps working; **Renew…** gives it one.
- Removing the rule, editing the item, deleting it or locking the vault each stops the signing at once.
- After a rescue or a restore from a backup, all rules are removed. Allow the ones you want to keep using again.
- Only Ed25519 keys work, and only for Git signatures. They cannot be used to log in to servers.
- **A rule cannot be limited to one repository.** The data to be signed holds only a short value computed from the contents. Gluon also cannot tell for certain which program asked. Besides commits, a rule can sign tags and signed pushes (`git push --signed`). Use a different key for servers that identify people by signed pushes, and for systems that release automatically on a signed tag.

Try it in one repository first. Your usual SSH settings do not change. In the second command, replace `YOUR PUBLIC KEY` with your own public key, the single line that starts with `ssh-ed25519 …`.

```bash
printf '#!/bin/sh\nSSH_AUTH_SOCK="$HOME/.gluon-dev/agent.sock" exec /usr/bin/ssh-keygen "$@"\n' > ~/.gluon-dev/sign && chmod 700 ~/.gluon-dev/sign
```

```bash
git config gpg.format ssh && git config gpg.ssh.program "$HOME/.gluon-dev/sign" && git config user.signingkey 'key::YOUR PUBLIC KEY' && git config commit.gpgsign true
```

On GitHub, add the same public key as a Signing Key.

### Using it from the terminal and AI (`vlt`)

`vlt` is a command that only asks Gluon’s background helper to do things. It is inside the app at `Contents/Helpers/vlt`, and holds neither the vault nor any keys. Only `vlt read` has been tried on a real Mac. The rest has only been checked by automated tests.

To set it up, open **Use in the Terminal and with AI** on an item's page.

1. Under **Set Up vlt…**, copy the command that tells your terminal where `vlt` is, and run it yourself. Gluon does not change your settings.
2. Under **Make a Rule…**, choose the destination, the path and the operations to allow.
3. Copy the **Command to give to an AI** that appears, and give it to your AI.

Settings (⌘,) shows what was used under **Activity**. It covers only the last 200 uses, and is kept only in the background helper's memory. It disappears from the screen when the vault locks, and is lost when the background helper stops.

**1. Use an API without showing the secret.** Gluon’s background helper adds the secret, sends the request and returns only the answer. The AI that asked never sees the secret.

```bash
vlt http RULE_NAME GET /v1/me
```

- Allow a rule first. It sets the destination (`https` only), port, methods, paths, how the secret is attached, the size of the body and the number of uses per hour. If any one of these does not match, nothing is sent.
- A path is either a single one, like `/v1/me`, or everything below a point, like `/v1/*`. **Anything after `?` is not restricted.** For an API with operations that cannot be undone, keep the paths and methods narrow.
- Redirects are not followed. If the answer contains the secret, it is not passed on.
- Only secrets that cannot be guessed can be used (as a guide, 16 or more random characters). You cannot make a rule for a password that is short or easy to remember.
- If the other side disconnects without answering, macOS may send a GET request two or three times. Each one sent counts toward the rule's limit.
- The hourly limit, the end after 30 days, stopping on lock or edit, and the record of uses all work as they do for Git signing rules.
- The destination must be a name. Numeric addresses such as `127.0.0.1` and `localhost` cannot be used.

**2. Get a secret as text.**

```bash
vlt read "op://Gluon/ITEM_NAME/password"
```

You can copy the `op://…` reference from **How to refer to a field** on the item's page.

- Gluon’s background helper asks you every time. A rule cannot skip this.
- The text stays in your terminal's history and in the program that asked. Have an AI use `vlt http` whenever you can.
- The message also shows the name of the program that asked. Any program can claim any name, so treat it only as a hint.
- A wrong name, two items with the same name, a refusal and a locked vault all give the same answer. There is no command that lists items.

**3. Start a command with secrets in its environment.** Every variable whose whole value is an `op://…` reference gets the secret instead.

```bash
TOKEN="op://Gluon/ITEM_NAME/credential" vlt run -- npm publish
```

- With `--env-file .env` before the `--`, the `NAME=value` lines of that file are used too. The file can hold references instead of secrets. `$NAME` is not expanded.
- Gluon asks once for each reference. If even one is not given, the command is not started.
- The command, and every program it starts, can see the secrets. So can other programs that run as you on this Mac, because they can read the environment. **If the command prints a secret, it is not hidden.** Let an AI use `vlt http` whenever possible.

### Your items on your phone

**This is still being built. On a real iPhone, only connecting to the Mac has been tried so far, and on a real Android phone nothing yet.** Build and install the app as in step 3 of the next section. Steps for trying it are in [docs/tryout-phone.md](docs/tryout-phone.md) (in Japanese).

- On the Mac, choose **Make a Backup…**, send the file to the phone (AirDrop, or a USB cable for Android), and open it with Gluon.
- What comes from a backup is a copy for reading, with its own password. Changes on the Mac arrive when you bring a new backup. With syncing, which is a trial, changes arrive by themselves, and you can add, change and delete items on the phone too. Favorites, tags, the archive, the trash, large type and the list of passwords that were made work as on the Mac.
- After you open it with the password, a face or a finger opens it for 14 days. It locks as soon as you leave the app.
- iPhone: to fill in passwords, one-time codes and passkeys in Safari and other apps, turn on Gluon Dev in Settings → General → AutoFill & Passwords. Cards and addresses go in one text at a time: touch and hold a field, then choose AutoFill.
- Android: to fill in passwords, one-time codes, cards and addresses in Chrome and other well-known browsers, use **AutoFill** in the settings of the app. Chrome also needs **Autofill using another service** in its own settings. Other apps are filled in only if the site of the item names that app as its own. Passkeys work in the same browsers from Android 14 on.
- While syncing is on, both also save what you type in a browser or another app, and make passkeys, without opening Gluon. On iPhone, saving passwords needs iOS 26.2. A phone that only has a copy from a backup saves nothing, and says so.

### Approving from your phone (Android or iPhone)

When you are away from the Mac, you can answer a `vlt read` request with the fingerprint or face on your phone. **This is still being built. The relay server is public, but none of this has been tried on a real phone yet.** The steps for trying it are in [docs/tryout-phone.md](docs/tryout-phone.md) (in Japanese).

- The request appears on the Mac and the phone at the same time. The first answer counts. The phone waits for up to 100 seconds.
- Even when the Mac is locked, approving on the phone hands over only the one secret that was asked for, then closes at once. To other programs, the vault still looks locked.
- You can approve while locked only for 14 days after you open the vault with your master password, once the phone is connected, and only while the background helper is running.
- The phone can only answer `vlt read`. It cannot be used to show or edit items on the Mac, or to fill in browsers.
- Android needs version 12 or later, and a fingerprint or face that Android rates as strong. On some models, face unlock cannot be used.

There are four steps to set it up.

1. Choose a relay server. Quantum Box runs one at `https://gluon-relay-dev.txcloud.app`, which is updated whenever something lands on `main` (Tachyon Cloud App, `tachyon.yml`). To run it on your own Cloudflare account:

```bash
cd relay && npx wrangler deploy -c own/wrangler.jsonc
```

2. Install the Mac app with that address. Without it, the app has no phone feature, and everything else works the same. Give it again each time you replace the app.

```bash
RELAY=https://YOUR_RELAY_SERVER DEVELOPMENT_TEAM=YOUR_TEAM_ID apple/install.sh
```

3. Build and install the phone app. For either one, connect the phone with a cable first. The first line is for Android, the second for iPhone. Both build the vault too, which needs Rust with the targets of that phone, and for Android also the NDK:

```bash
rustup target add aarch64-linux-android x86_64-linux-android   # Android
rustup target add aarch64-apple-ios                            # iPhone
```

Then:

```bash
(cd android && ./gradlew installDebug)
IPHONE=NAME_OF_YOUR_IPHONE DEVELOPMENT_TEAM=YOUR_TEAM_ID apple/phone.sh
```

4. On the Mac, go to Settings (⌘,), open **Phone**, press **Add a Phone…** and scan the QR code with your phone. Finally, confirm on the Mac that it is you.

Notifications need a Firebase or Apple key on the relay server ([docs/adr/0007](docs/adr/0007-phone.md)). Without one, open the phone app yourself when a request comes in.

## How it works

Think of safes inside safes.

1. Your **master password** makes a key that opens a box.
2. Inside the box is the **root key**. It is random, not made from your password.
3. A key made from the root key opens the **key for each item**.
4. The item's key opens the **key for that one version**, and that finally opens the contents.

The keys are separate so that, later on, you can share a single item or a vault with someone, or change only your password.

| Concern | Protection | Technical name |
| --- | --- | --- |
| Someone steals the file and tries every password | Each attempt costs 64 MB of memory and time | Argon2id |
| Someone reads the contents, or changes a single character | The contents are sealed. An envelope that was changed does not open | XChaCha20-Poly1305 |
| Someone swaps an envelope's contents with another item's | The seal records which item and which version it is | Additional authenticated data (AAD) |
| Someone makes an envelope that opens with many keys, to test many passwords at once | The seal is marked for one key only | Key commitment (HMAC-SHA256) |
| Someone guesses a secret's length from the envelope's size | Small items are all padded to the same size | Padding (Padmé) |
| The same key is reused for another purpose | Each purpose has its own key | HKDF-SHA256 |
| The whole store is replaced with an older one | The last state seen is recorded outside the store | TrustCheckpoint |
| The relay server reads or changes a request to the phone | Requests are sealed with a key passed directly by QR code | ChaCha20-Poly1305 |
| Someone fakes the phone's "yes", or reuses it for another request | A key that cannot leave the phone and a one-time key for each request make an answer that works only for that message | Key agreement (ECDH, P-256) |

## If you forget your password

The recovery code is a second keyhole on the box that holds the root key. It is 58 random characters, so it cannot be broken by trying every combination.

- **It is not your master password.** You choose the password and use it every day. Gluon makes the recovery code, and you use it only if you forget the password.
- It is saved as a one-page PDF. The app reads the file back and checks that the code opens the vault before it registers the code. If you cancel or saving fails, the previous code keeps working. Your master password is not in the PDF.
- **Anyone who has both the PDF and the vault can open every secret.** Print it or move it to a USB drive, then delete the file from this Mac.
- You can also print it, or copy it by hand from the screen. You are not asked to type it back in, so **the app cannot notice a mistake you make when writing it by hand.** It also cannot tell whether the paper printed correctly.
- Until you make a recovery code, forgetting your password means losing everything. The app says so on screen too.
- Right after a backup is made, every item is opened again from the backup file alone. If that fails, the backup is not kept.
- The Mac app also makes backups by itself. While the vault is open, it makes one if anything has changed, reads it back to check it, and keeps 30 days' worth. At first they are stored on this Mac, so if the Mac breaks they are lost with it. In Settings (⌘,) under **Backups**, you can change this to a folder on an external disk ([docs/adr/0006](docs/adr/0006-automatic-backups.md)).
- Restoring does not touch the original vault. It makes a separate vault in which every key is new. If even one item is damaged, it makes nothing.

If you lose both the code and your backups, and also forget your password, nobody can open the vault.

## If your password or recovery code leaks

`rotate` replaces the root key, the key for each item, the password and the recovery code. It is like moving house: not only the lock on the front door but every key to the boxes inside is replaced.

```bash
cargo run -p vlt-dev -- --dir ./demo rotate
```

- It completes a new vault next to the old one, compares every item, then swaps them at once. If it stops on the way, the old vault is still there.
- Do not throw away the old recovery code until it says that the replacement is complete.
- If it stops on the way, you are told the next time you open the vault. You cannot save anything until you either run it again or cancel it.
- Backups you made before still open with the old password. Make a new one, then delete them. Only the app's automatic backups are handled for you: once you have opened the vault with the new password and a new backup has been checked, the earlier ones are deleted.
- You cannot take back the contents of a copy that was already stolen. Change the passwords inside it on each service too.

## Parts

| Name | Role |
| --- | --- |
| `vault-types` | Numbers, limits and errors |
| `vault-format` | The stored format. Refuses anything that could be written in more than one way |
| `vault-crypto` | Keys and encryption |
| `vault-store` | A store (SQLite) that holds only sealed data. Handles neither keys nor contents |
| `vault-platform` | The record kept outside the store |
| `vault-protocol` | Creating, unlocking, reading and writing, recovery and backups. The only part that holds keys |
| `vault-import` | Reads files that other apps export (1PUX and CSV) |
| `vault-use` | Decides which sites an item may be used on and whether an HTTP request may be sent, signs for passkeys and Git, and counts the uses of rules |
| `vault-service` | Takes vault operations as numbers and bytes |
| `vault-ffi` | The seam with Swift. The only place where `unsafe` is allowed |
| `vault-sync` | The rules for syncing between devices, with old and post-quantum cryptography together. A trial, only in a build with `SYNC` ([docs/adr/0008](docs/adr/0008-sync.md)) |
| `vault-link` | Ties an open vault to `vault-sync`, and keeps on disk what is needed to go on |
| `vlt-dev` | A development command that opens the vault file directly |
| `apple/` | The Mac app's window and background helper, the extension for Safari and other apps, the program for Chrome, and the `vlt` command. Only the background helper contains the vault |
| `chrome/` | The Chrome extension, and in `chrome/safari/` what differs in Safari |
| `android/` | The Android app: the same as on the iPhone |
| `apple/Phone`, `PhoneVault`, `PhoneFill` | The iPhone app: a copy of the vault, AutoFill, and the answers to requests |
| `relay/` | The relay server between the Mac and the phone. It keeps sealed messages for a few minutes |
| `sync/` | The server for syncing. It keeps sealed changes in order. Quantum Box runs one as a trial, only for secrets that you can replace (`tachyon.yml`) |

## What it cannot protect against yet

- The record that `vlt-dev` keeps is an ordinary file. If someone replaces both the store and the record, it cannot tell. The Mac app keeps its record in a keychain that only Gluon’s background helper can use.
- If the Mac app's window is taken over, the item names and any values you allowed to be shown can be read while the vault is open. If you allow a request without reading the message, a different secret can be handed over.
- A secret filled into a browser belongs to that page. A compromised site or another extension can read it. The Chrome extension avoids hidden fields, but cannot recognize every way of hiding one.
- On pages where Safari gives only the host name, Gluon cannot tell whether the page is `https`, or its port number. The message says so.
- When you choose a suggestion under a login field, Gluon does not know which page it will be filled into. macOS decides whether the suggestion fits the page. The message shows the site saved in the item.
- The browser checks whether the page asking for a passkey really belongs to the site. Gluon cannot see this. Check that the site in the message matches what you just did.
- If you delete an item that contains a passkey, you may no longer be able to get into that account. Set up another way to sign in first.
- While a Git signing rule exists and the vault is unlocked, any program running on this Mac can get signatures for commits and tags in any repository, up to the hourly limit.
- While an HTTP rule exists and the vault is unlocked, any program running on this Mac can ask for requests within the rule. If the destination server returns the secret in a different form, Gluon may not detect it.
- If the Mac is taken over while the vault is unlocked, the contents can be read.
- If you approve a request on your phone without reading it, a secret you did not ask for is handed over. From a distance you cannot see what is happening on the Mac. If you do not recognize the request, refuse it.
- The owner of the relay server can learn when requests come in, and the addresses of the Mac and the phone. They can also stop the requests. They cannot read the contents.
- While a phone is connected, the Mac's background helper keeps a sealed key in memory, even when the vault is locked. It opens only together with the phone's key.
- Keys are cleared, but Gluon cannot prevent the OS from leaving a copy of memory on disk.
- You can hide the padlock in the menu bar in Settings. If you do, nothing shows whether the vault is open once you close the window.
- A simple master password will be broken sooner or later.
- If someone steals both your recovery code or password and a copy of the vault from that time, they can also read later secrets and make forgeries. If you notice this, replace the keys with `rotate` (**Replace the keys** in the app). You cannot take back the contents of the stolen copy ([docs/adr/0003](docs/adr/0003-root-rotation.md)).
- macOS keeps copies in memory of secrets shown in the app's window or put on the clipboard. Only the memory that the Rust side has finished with and returned can be cleared.
- A malicious app running on the same Mac can delete the vault or make a copy of it.
- Power loss during a write was tested with a model built from recorded writes. The power was not cut on a real machine.

## Development

```bash
cargo test --workspace
```

```bash
node --test chrome/test/*.test.mjs
```

```bash
cd relay && npm ci && npm test
cd ../sync && npm ci && npm test
```

```bash
cd android && ./gradlew testDebugUnitTest lintDebug
```

The test for the Android key is `android/test-key.sh`. With an empty emulator running, it registers a test PIN and fingerprint and does everything automatically, including touching the sensor. CI runs it every time as well.

The second command tests the Chrome extension. It needs Swift from Xcode, and Playwright's Chromium for testing. CI uses the Chrome for Testing that is already on GitHub's Macs.

[docs/verification.md](docs/verification.md) (in Japanese) describes what the formal verification covers and its limits.

The authoritative design is "Secure Vault Core 詳細設計 v0.3" (detailed design) in our internal Library, and the scope of the prototype is in "1Password代替の試作 設計書 v0.2" (design of the 1Password replacement prototype). Decisions are recorded in [docs/adr](docs/adr) (in Japanese). [docs/crypto-review.md](docs/crypto-review.md) describes the cryptography in English for an outside reviewer.
