# Which of the two Gluons is built. For the scripts beside it, which load this file.
#
# "dev" is for trying things out on the owner's own Mac. "release" is the one for daily use. macOS, iOS and Android
# take them for two different apps, so neither can touch the other's vault, notes in the keychain, or settings.
#
# A new product name changes the values here, in Core/Edition.swift and under "settings" in project.yml. check.sh
# fails if they do not agree.
EDITION=${EDITION:-dev}
case $EDITION in
    dev) gluon_id=com.quantum-box.gluon-dev gluon_name='Gluon Dev' gluon_chrome=com.quantum_box.gluon_dev
        gluon_relay='' gluon_sync='' ;; # only those in RELAY and SYNC
    # Its own servers (tachyon.yml), so that trying something out never touches what is in daily use. Every Gluon that
    # somebody has asks for them under these names, so they must stay.
    release) gluon_id=com.quantum-box.gluon gluon_name=Gluon gluon_chrome=com.quantum_box.gluon
        gluon_relay=https://gluon-relay.txcloud.app gluon_sync=https://gluon-sync.txcloud.app ;;
    *) echo "EDITION is neither dev nor release: $EDITION" >&2; exit 1 ;;
esac
# Where the Gluon for other people looks for new versions. Of GitHub, so that it stays when the product name changes.
# It must be right in the first version that anybody gets: the later ones are found there.
gluon_feed=https://github.com/quantum-box/gluon/releases/latest/download/appcast.xml
gluon_downloads=https://github.com/quantum-box/gluon/releases/download
# The public half of the key that signs the versions. The other half is only in the owner's keychain (docs/release.md).
# An app that somebody has takes only versions signed with that one, so this must not change.
gluon_update_key='6GMZZD+C5oRnHI1ozU6gWu6MDHLAmYCk7aokehTSzK8='
# The Chrome extension that may ask. The store gives the released one another ID; see chrome/store.md.
gluon_extension=pncglncehonaijjdkgdmelnngjejmcgk
export EDITION
# Apple's own mark in the certificates that are for apps outside its store.
developer_id='certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'
