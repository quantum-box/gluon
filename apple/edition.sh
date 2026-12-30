# Which of the two Gluons is built. For the scripts beside it, which load this file.
#
# "dev" is for trying things out on the owner's own Mac. "release" is the one for other people. macOS takes them for
# two different apps, so neither can touch the other's vault, notes in the keychain, or settings.
#
# A new product name changes the values here, in Core/Edition.swift and under "settings" in project.yml. check.sh
# fails if they do not agree.
EDITION=${EDITION:-dev}
case $EDITION in
    dev) gluon_id=com.quantum-box.gluon-dev gluon_name='Gluon Dev' gluon_chrome=com.quantum_box.gluon_dev ;;
    release) gluon_id=com.quantum-box.gluon gluon_name=Gluon gluon_chrome=com.quantum_box.gluon ;;
    *) echo "EDITION is neither dev nor release: $EDITION" >&2; exit 1 ;;
esac
export EDITION
# Apple's own mark in the certificates that are for apps outside its store.
developer_id='certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'
