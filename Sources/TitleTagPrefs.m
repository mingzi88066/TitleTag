// SPDX-License-Identifier: MIT
//
// TitleTagPrefs — the Settings pane for the TitleTag tweak. The rows in
// Root.plist name the package's preference domain; Preferences reads and
// writes them and posts the domain's `/changed` notification after every
// change, which the tweak listens for.
#import <Preferences/PSListController.h>

@interface TitleTagPrefsRootListController : PSListController
@end

@implementation TitleTagPrefsRootListController

- (NSArray *)specifiers {
    if (_specifiers == nil) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

@end
