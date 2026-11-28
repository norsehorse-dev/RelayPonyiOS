//
//  ShareViewController.swift
//  RelayPonyShareExtension
//
//  Principal class of the share extension. A thin UIKit shell that hosts ShareSendView and owns
//  the one thing SwiftUI can't do from an extension: bringing the RelayPony app forward.
//

import UIKit
import SwiftUI

final class ShareViewController: UIViewController {

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        let root = ShareSendView(
            extensionContext: extensionContext,
            openApp: { [weak self] url, done in
                guard let self else { return done(false) }
                self.openHostApp(url, completion: done)
            },
            onFinished: { [weak self] in
                self?.extensionContext?.completeRequest(returningItems: nil)
            },
            onCancelled: { [weak self] in
                self?.extensionContext?.cancelRequest(withError: NSError(
                    domain: "app.relaypony.share", code: 0,
                    userInfo: [NSLocalizedDescriptionKey: "Cancelled"]
                ))
            }
        )

        let host = UIHostingController(rootView: root)
        addChild(host)
        view.addSubview(host.view)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.didMove(toParent: self)
    }

    /// Open the containing app. Share extensions have no public API for this, so the call goes
    /// to the UIApplication found up the responder chain. If that ever stops working, completion
    /// gets false and the sheet tells the user to open RelayPony, which picks the batch up then.
    private func openHostApp(_ url: URL, completion: @escaping (Bool) -> Void) {
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        var responder: UIResponder? = self
        while let current = responder {
            if current is UIApplication, current.responds(to: selector) {
                typealias OpenFn = @convention(c) (
                    AnyObject, Selector, NSURL, NSDictionary, @escaping @convention(block) (Bool) -> Void
                ) -> Void
                let fn = unsafeBitCast(current.method(for: selector), to: OpenFn.self)
                let done: @convention(block) (Bool) -> Void = { ok in
                    DispatchQueue.main.async { completion(ok) }
                }
                fn(current, selector, url as NSURL, NSDictionary(), done)
                return
            }
            responder = current.next
        }
        completion(false)
    }
}
