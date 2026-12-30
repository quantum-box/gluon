import Foundation
import GluonCore

/// What went wrong, for the owner of a phone. The words of the Mac speak of things that are not here.
func said(_ error: any Error) -> String {
    switch error {
    case Failure.unlockFailed: String(localized: "That password didn’t open it.")
    case Failure.notABackup: String(localized: "This isn’t a Gluon backup, or it’s damaged.")
    case Failure.unsupportedFormat: String(localized: "This was made with a newer Gluon. Update this app first.")
    case Failure.weakPassword: String(localized: "That password is too easy to guess. Use at least 12 characters.")
    case Failure.codeMistyped: String(localized: "The recovery code has a typing mistake.")
    case Failure.recoveryNotConfigured: String(localized: "This backup has no recovery code. Use its password.")
    case Failure.resourceLimit: String(localized: "This is too large for Gluon.")
    case Failure.sessionExpired: String(localized: "Gluon was locked. Open it again.")
    case Failure.busy: String(localized: "Gluon is busy. Try again in a moment.")
    case Failure.notFound: String(localized: "It’s no longer there.")
    case Failure.storage, Failure.notCommitted: String(localized: "Couldn’t read or write on this iPhone. Check that there’s free space.")
    case Failure.integrityFailure, Failure.rollbackRejected, Failure.anchorMissing, Failure.trialFormat:
        String(localized: "The vault on this iPhone is damaged. Remove it, then bring it from your Mac again.")
    case Latch.Shut.failed: String(localized: "Couldn’t confirm it’s you. Enter your password.")
    default: String(localized: "That didn’t work. Try again.")
    }
}
