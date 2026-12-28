// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#import <Foundation/Foundation.h>

// Shows Apple's Terms page over `host` (a UIViewController) with Agree / Disagree buttons, and
// reports the user's choice once, on the main queue, after the sheet is gone. Agreement is only
// ever reported after the user confirmed it in an alert. With no `page`, shows an error instead.
//
// `headers` are added to the page's own requests to `baseURL`'s host. UIKit and WebKit are looked
// up at run time, so the hooked daemons that never call this do not load them.
void idroid_show_terms_sheet(id host, NSData* page, NSURL* baseURL, NSString* userAgent,
                             NSDictionary<NSString*, NSString*>* headers,
                             void (*log)(const char* message), void (^completion)(BOOL agreed));
