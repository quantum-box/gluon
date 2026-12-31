import Foundation
import GluonCore

/// The same where another person is at the other end, and not the owner's Mac.
func saidOfPeople(_ error: any Error) -> String {
    switch error {
    case Failure.badSyncCode: String(localized: "This isn’t a code for sharing, or it no longer works. Ask the other person for a new one.")
    case Failure.notConfirmed: String(localized: "The other person didn’t answer in time. Start again with a new code.")
    case Latch.Shut.over: String(localized: "This needs Face ID or Touch ID. Lock Gluon, open it with your password, and try again.")
    case Latch.Shut.failed: String(localized: "Couldn’t confirm it’s you. Nothing was changed.")
    default: said(error)
    }
}

/// The owner has only one to remember, so what was typed here has to be the one of the Mac.
struct OtherPassword: Error {}

/// What went wrong, for the owner of a phone. The words of the Mac speak of things that are not here.
func said(_ error: any Error) -> String {
    switch error {
    case is OtherPassword: String(localized: "That isn’t the master password of your Mac. Type it again.")
    case Failure.unlockFailed: String(localized: "That password didn’t open it.")
    case Failure.notABackup: String(localized: "This isn’t a Gluon backup, or it’s damaged.")
    case Failure.unsupportedFormat: String(localized: "This was made with a newer Gluon. Update this app first.")
    case Failure.weakPassword: String(localized: "That password is too easy to guess. Use at least 12 characters.")
    case Failure.codeMistyped: String(localized: "The recovery code has a typing mistake.")
    case Failure.recoveryNotConfigured: String(localized: "This backup has no recovery code. Use its password.")
    case Failure.resourceLimit: String(localized: "This is too large for Gluon.")
    case Failure.sessionExpired: String(localized: "Gluon was locked. Open it again.")
    case Failure.busy: String(localized: "Gluon is busy. Try again in a moment.")
    case Failure.badSite: String(localized: "Write the address of the site like “https://example.com”.")
    case Failure.badOneTimeCode: String(localized: "The setup key of the one-time code can’t be read. Copy it exactly as the site shows it, or scan its QR code.")
    case Failure.badKey: String(localized: "This key can’t be used. Only Ed25519 SSH keys without a passphrase work.")
    case Failure.revisionConflict: String(localized: "This item was changed somewhere else first. Look at it, then try again.")
    case Failure.indeterminate: String(localized: "It’s not certain that this was saved. Look at the item before you try again.")
    case Failure.notFound: String(localized: "It’s no longer there.")
    case Failure.storage, Failure.notCommitted: String(localized: "Couldn’t read or write on this iPhone. Check that there’s free space.")
    case Failure.integrityFailure, Failure.rollbackRejected, Failure.anchorMissing, Failure.trialFormat:
        String(localized: "The vault on this iPhone is damaged. Remove it, then bring it from your Mac again.")
    case Failure.badSecretKey: String(localized: "The Secret Key or the password is wrong. Use the master password that your Mac had when you made the Secret Key.")
    case Failure.oldSecretKey: String(localized: "This Secret Key is no longer in use. Look for the newest one.")
    case Failure.tooManyTries: String(localized: "There were too many tries. Wait an hour, then try again.")
    case Failure.badSyncCode: String(localized: "This isn’t a code for adding a device, or it no longer works. Show a new one on your Mac.")
    case Failure.notConfirmed: String(localized: "Your Mac didn’t answer in time. Show a new code there, and scan it.")
    case Failure.phoneUnreachable, Failure.syncUnreachable: String(localized: "Can’t reach the server. What’s on this iPhone still works, and Gluon will try again.")
    case Failure.syncUnknown: String(localized: "The sync server doesn’t know this vault. Stop syncing here, then connect again.")
    case Failure.syncShut: String(localized: "This iPhone isn’t let in any more. It may have been removed on your Mac.")
    case Failure.syncFull: String(localized: "The sync server has no room for more.")
    case Failure.syncRefused: String(localized: "What came from the sync server doesn’t fit together. Nothing was taken from it.")
    case Failure.syncConflicting: String(localized: "Your devices contradict each other. Look at the list of devices on your Mac.")
    case Latch.Shut.failed: String(localized: "Couldn’t confirm it’s you. Enter your password.")
    default: String(localized: "That didn’t work. Try again.")
    }
}
