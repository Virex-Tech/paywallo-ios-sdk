#include "PaywalloTestKeychainGuard.h"

extern void paywallo_install_test_keychain(void);

__attribute__((constructor)) static void install_at_bundle_load(void) {
    paywallo_install_test_keychain();
}

void paywallo_test_keychain_guard_anchor(void) {}
