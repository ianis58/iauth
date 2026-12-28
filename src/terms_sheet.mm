// SPDX-License-Identifier: GPL-3.0-or-later
//
// The iCloud Terms & Conditions page that Apple serves to Macs, for iDroid's Settings.

#include "terms_sheet.h"

#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#include <dlfcn.h>

// Only headers are used from UIKit / WebKit: classes come from NSClassFromString, never from a
// linked symbol. Keep it that way when editing (no [UIFoo ...], no extern constants).
#define RUNTIME_CLASS(name) NSClassFromString(@#name)

static NSString* const kBridgeName = @"idroidTerms";

@interface IDroidTermsSheet : NSObject <WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler>
@property(nonatomic, strong) UIViewController* content;
@property(nonatomic, strong) UINavigationController* navigation;
@property(nonatomic, strong) UIBarButtonItem* agreeButton;
@property(nonatomic, strong) WKWebView* webView;
@property(nonatomic, copy) void (^completion)(BOOL agreed);
@property(nonatomic, assign) void (*log)(const char* message);
@property(nonatomic, assign) BOOL finished;
@end

// The sheet on screen. Nothing else owns it: buttons and web views hold their targets weakly.
static IDroidTermsSheet* g_sheet = nil;

static bool host_in_domain(NSString* host, NSString* domain) {
  host = host.lowercaseString;
  return [host isEqualToString:domain] || [host hasSuffix:[@"." stringByAppendingString:domain]];
}

static bool is_apple_host(NSString* host) {
  return host_in_domain(host, @"icloud.com") || host_in_domain(host, @"icloud.com.cn") ||
         host_in_domain(host, @"apple.com") || host_in_domain(host, @"apple.com.cn");
}

static UIViewController* topmost(UIViewController* vc) {
  while (vc.presentedViewController && !vc.presentedViewController.isBeingDismissed) {
    vc = vc.presentedViewController;
  }
  return vc;
}

static UIAlertController* make_alert(NSString* title, NSString* message) {
  return [RUNTIME_CLASS(UIAlertController) alertControllerWithTitle:title
                                                            message:message
                                                     preferredStyle:UIAlertControllerStyleAlert];
}

static UIAlertAction* make_action(NSString* title, UIAlertActionStyle style, void (^handler)(void)) {
  return [RUNTIME_CLASS(UIAlertAction) actionWithTitle:title
                                                style:style
                                              handler:^(UIAlertAction*) {
                                                if (handler) handler();
                                              }];
}

// Stands in for the object a Mac's account settings give this page. The page's own Agree button
// only opens our confirmation: a script can never agree on the user's behalf.
static NSString* bridge_script(NSString* host, NSDictionary<NSString*, NSString*>* headers) {
  NSData* json = [NSJSONSerialization dataWithJSONObject:@{@"host": host ?: @"", @"headers": headers ?: @{}}
                                                 options:0
                                                   error:nil];
  if (!json) return nil;
  NSString* config = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
  return [NSString stringWithFormat:
      @"(function(cfg) {\n"
       "  if (location.hostname !== cfg.host) return;\n"
       "  var tell = function(name) {\n"
       "    return function() { window.webkit.messageHandlers.%@.postMessage(name); };\n"
       "  };\n"
       "  Object.defineProperty(window, 'prefpaneSetupserviceJSLoaded', {value: true});\n"
       "  window.InternetAccount = {\n"
       "    agreedToTerms: false,\n"
       "    transferCookie: function() {}, log: function() {}, register: function() {},\n"
       "    resizeToWindow: function() {},\n"
       "    cancel: tell('cancel'), confirmWithCallback: tell('agree'), updateSucceeded: tell('agree')\n"
       "  };\n"
       "  var ours = function(url) {\n"
       "    try { return new URL(url, document.baseURI).origin === location.origin; }\n"
       "    catch (e) { return false; }\n"
       "  };\n"
       "  var open = XMLHttpRequest.prototype.open, send = XMLHttpRequest.prototype.send;\n"
       "  XMLHttpRequest.prototype.open = function(method, url) {\n"
       "    this.idroidOurs = ours(url);\n"
       "    return open.apply(this, arguments);\n"
       "  };\n"
       "  XMLHttpRequest.prototype.send = function() {\n"
       "    if (this.idroidOurs) {\n"
       "      for (var k in cfg.headers) this.setRequestHeader(k, cfg.headers[k]);\n"
       "    }\n"
       "    return send.apply(this, arguments);\n"
       "  };\n"
       "  var fetch = window.fetch;\n"
       "  window.fetch = function(input, init) {\n"
       "    var request = new Request(input, init);\n"
       "    if (ours(request.url)) {\n"
       "      for (var k in cfg.headers) request.headers.set(k, cfg.headers[k]);\n"
       "    }\n"
       "    return fetch.call(window, request);\n"
       "  };\n"
       "})(%@);",
      kBridgeName, config];
}

// Runs in every frame, as the text may be in an embedded one. Agree stays disabled until some
// visible frame has text on screen: never offer a blank contract.
static NSString* shown_script() {
  return [NSString stringWithFormat:
      @"(function() {\n"
       "  var timer = setInterval(function() {\n"
       "    if (window.innerWidth < 200 || window.innerHeight < 100 || !document.body) return;\n"
       "    if (document.body.innerText.trim().length < 40) return;\n"
       "    clearInterval(timer);\n"
       "    window.webkit.messageHandlers.%@.postMessage('shown');\n"
       "  }, 500);\n"
       "})();",
      kBridgeName];
}

static void add_script(WKWebViewConfiguration* config, NSString* source, BOOL mainFrameOnly) {
  WKUserScript* script = [(WKUserScript*)[RUNTIME_CLASS(WKUserScript) alloc]
        initWithSource:source
         injectionTime:WKUserScriptInjectionTimeAtDocumentStart
      forMainFrameOnly:mainFrameOnly];
  [config.userContentController addUserScript:script];
}

@implementation IDroidTermsSheet

- (void)logLine:(NSString*)line {
  if (self.log) self.log(line.UTF8String ?: "");
}

- (void)finish:(BOOL)agreed {
  if (self.finished) return;
  self.finished = YES;
  [self logLine:agreed ? @"user agreed" : @"closed without agreeing"];
  [self.webView stopLoading];
  [self.webView.configuration.userContentController removeScriptMessageHandlerForName:kBridgeName];
  void (^completion)(BOOL) = self.completion;
  self.completion = nil;
  void (^done)(void) = ^{
    g_sheet = nil;
    if (completion) completion(agreed);
  };
  UIViewController* presenter = self.navigation.presentingViewController;
  if (presenter) {
    [presenter dismissViewControllerAnimated:YES completion:done];
  } else {
    done();
  }
}

- (void)disagreeTapped {
  [self finish:NO];
}

- (void)agreeTapped {
  if (self.finished || !self.agreeButton.enabled || self.navigation.presentedViewController) return;
  UIAlertController* alert =
      make_alert(@"Terms and Conditions",
                 @"Do you agree to Apple's iCloud Terms and Conditions shown on this page? "
                  "Your agreement is recorded on your Apple Account.");
  [alert addAction:make_action(@"Cancel", UIAlertActionStyleCancel, nil)];
  [alert addAction:make_action(@"Agree", UIAlertActionStyleDefault, ^{ [self finish:YES]; })];
  [self.navigation presentViewController:alert animated:YES completion:nil];
}

- (void)webView:(WKWebView*)webView didFinishNavigation:(WKNavigation*)navigation {
  (void)webView;
  (void)navigation;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
    if (!self.finished && !self.agreeButton.enabled) [self logLine:@"page still shows no text after 20 s"];
  });
}

- (void)webView:(WKWebView*)webView
    didFailProvisionalNavigation:(WKNavigation*)navigation
                       withError:(NSError*)error {
  (void)webView;
  (void)navigation;
  [self logLine:[NSString stringWithFormat:@"page failed err=%@:%ld", error.domain,
                                           static_cast<long>(error.code)]];
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView*)webView {
  (void)webView;
  self.agreeButton.enabled = NO;
  [self logLine:@"web content process ended"];
}

- (void)webView:(WKWebView*)webView
    decidePolicyForNavigationAction:(WKNavigationAction*)action
                    decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
  (void)webView;
  NSURL* url = action.request.URL;
  bool main_frame = action.targetFrame == nil || action.targetFrame.isMainFrame;
  bool allowed = !main_frame || [url.scheme isEqualToString:@"about"] ||
                 ([url.scheme.lowercaseString isEqualToString:@"https"] && is_apple_host(url.host));
  if (!allowed) [self logLine:@"blocked a link that leaves Apple's sites"];
  decisionHandler(allowed ? WKNavigationActionPolicyAllow : WKNavigationActionPolicyCancel);
}

// Links that ask for a new window open in place; swipe back to return.
- (WKWebView*)webView:(WKWebView*)webView
    createWebViewWithConfiguration:(WKWebViewConfiguration*)configuration
               forNavigationAction:(WKNavigationAction*)action
                    windowFeatures:(WKWindowFeatures*)features {
  (void)configuration;
  (void)features;
  if (action.request.URL) [webView loadRequest:action.request];
  return nil;
}

- (void)userContentController:(WKUserContentController*)controller
      didReceiveScriptMessage:(WKScriptMessage*)message {
  (void)controller;
  if (!is_apple_host(message.frameInfo.securityOrigin.host)) return;
  if ([message.body isEqual:@"shown"]) {
    if (!self.agreeButton.enabled) [self logLine:@"page shows its text"];
    self.agreeButton.enabled = YES;
  } else if ([message.body isEqual:@"agree"]) {
    [self agreeTapped];
  } else if ([message.body isEqual:@"cancel"]) {
    [self finish:NO];
  }
}

@end

static void show_failure(UIViewController* host, void (^completion)(BOOL)) {
  UIAlertController* alert =
      make_alert(@"Cannot Show the Terms",
                 @"Apple's iCloud Terms and Conditions could not be loaded, so signing in to iCloud "
                  "cannot continue. Nothing was agreed to. Please try again.");
  [alert addAction:make_action(@"OK", UIAlertActionStyleDefault, ^{ completion(NO); })];
  [topmost(host) presentViewController:alert animated:YES completion:nil];
}

static void show_sheet(UIViewController* host, NSData* page, NSURL* baseURL, NSString* userAgent,
                       NSDictionary<NSString*, NSString*>* headers,
                       void (*log)(const char*), void (^completion)(BOOL)) {
  if (!RUNTIME_CLASS(WKWebView)) {
    dlopen("/System/Library/Frameworks/WebKit.framework/WebKit", RTLD_LAZY);
  }
  if (page.length == 0 || !RUNTIME_CLASS(WKWebView) || g_sheet) {
    if (log) log(page.length == 0 ? "no page to show" : "cannot open a web view");
    show_failure(host, completion);
    return;
  }

  IDroidTermsSheet* sheet = [[IDroidTermsSheet alloc] init];
  sheet.log = log;
  sheet.completion = completion;

  WKWebViewConfiguration* config =
      (WKWebViewConfiguration*)[[RUNTIME_CLASS(WKWebViewConfiguration) alloc] init];
  config.websiteDataStore = [RUNTIME_CLASS(WKWebsiteDataStore) nonPersistentDataStore];
  NSString* script = bridge_script(baseURL.host, headers);
  if (script) add_script(config, script, YES);
  add_script(config, shown_script(), NO);
  [config.userContentController addScriptMessageHandler:sheet name:kBridgeName];

  WKWebView* web = [(WKWebView*)[RUNTIME_CLASS(WKWebView) alloc] initWithFrame:CGRectMake(0, 0, 320, 480)
                                                                configuration:config];
  web.customUserAgent = userAgent;
  web.allowsBackForwardNavigationGestures = YES;
  web.navigationDelegate = sheet;
  web.UIDelegate = sheet;
  sheet.webView = web;

  UIViewController* content = (UIViewController*)[[RUNTIME_CLASS(UIViewController) alloc] init];
  content.title = @"iCloud Terms";
  content.view = web;
  content.navigationItem.leftBarButtonItem =
      [(UIBarButtonItem*)[RUNTIME_CLASS(UIBarButtonItem) alloc] initWithTitle:@"Disagree"
                                                                        style:UIBarButtonItemStylePlain
                                                                       target:sheet
                                                                       action:@selector(disagreeTapped)];
  sheet.agreeButton =
      [(UIBarButtonItem*)[RUNTIME_CLASS(UIBarButtonItem) alloc] initWithTitle:@"Agree"
                                                                        style:UIBarButtonItemStylePlain
                                                                       target:sheet
                                                                       action:@selector(agreeTapped)];
  sheet.agreeButton.enabled = NO;
  content.navigationItem.rightBarButtonItem = sheet.agreeButton;
  sheet.content = content;

  UINavigationController* nav = [(UINavigationController*)[RUNTIME_CLASS(UINavigationController) alloc]
      initWithRootViewController:content];
  nav.modalInPresentation = YES;  // no swipe to dismiss: it must end in a choice
  sheet.navigation = nav;

  g_sheet = sheet;
  [topmost(host) presentViewController:nav animated:YES completion:nil];
  [web loadData:page MIMEType:@"text/html" characterEncodingName:@"utf-8" baseURL:baseURL];
}

void idroid_show_terms_sheet(id host, NSData* page, NSURL* baseURL, NSString* userAgent,
                             NSDictionary<NSString*, NSString*>* headers,
                             void (*log)(const char* message), void (^completion)(BOOL agreed)) {
  void (^done)(BOOL) = [completion copy];
  dispatch_async(dispatch_get_main_queue(), ^{
    if (![host isKindOfClass:RUNTIME_CLASS(UIViewController)]) {
      if (log) log("no view controller to show the page over");
      done(NO);
      return;
    }
    show_sheet((UIViewController*)host, page, baseURL, userAgent, headers, log, done);
  });
}
