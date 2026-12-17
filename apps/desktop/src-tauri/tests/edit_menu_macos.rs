//! Run on the main thread, without activating the app or taking the user's keyboard.
fn main() {
    #[cfg(target_os = "macos")]
    {
        const TEST: &str = "command_z_in_a_browser_window_undoes_typing_not_a_move";
        let args: Vec<_> = std::env::args().skip(1).collect();
        let exact = args.iter().any(|arg| arg == "--exact");
        let matches = |filter: &str| {
            if exact {
                TEST == filter
            } else {
                TEST.contains(filter)
            }
        };
        let mut filters = Vec::new();
        let mut arguments = args.iter().map(String::as_str);
        while let Some(arg) = arguments.next() {
            match arg {
                "--ignored" => return,
                "--skip" => {
                    if arguments.next().is_some_and(matches) {
                        return;
                    }
                }
                "--format" | "--color" | "--test-threads" | "--logfile" => {
                    arguments.next();
                }
                filter if !filter.starts_with('-') => filters.push(filter),
                _ => {}
            }
        }
        if !filters.is_empty() && !filters.into_iter().any(matches) {
            return;
        }
        if args.iter().any(|arg| arg == "--list") {
            println!("{TEST}: test");
        } else {
            macos::run();
        }
    }
}

#[cfg(target_os = "macos")]
mod macos {
    use std::{
        cell::RefCell,
        sync::mpsc,
        time::{Duration, Instant},
    };

    use objc2::{ClassType, MainThreadMarker, define_class, msg_send, rc::Retained};
    use objc2_app_kit::{
        NSApplication, NSApplicationActivationPolicy, NSBackingStoreType, NSEvent,
        NSEventModifierFlags, NSEventType, NSWindow, NSWindowOrderingMode, NSWindowStyleMask,
    };
    use objc2_foundation::{NSDate, NSPoint, NSRect, NSRunLoop, NSSize, NSString};
    use objc2_web_kit::WKWebView;
    use river_pilot_lib::{EditMenu, startup::webview_configuration};
    use tauri::{
        Listener,
        menu::{MenuBuilder, SubmenuBuilder},
    };

    // Inactive apps have no key window. Supply only that choice to AppKit;
    // the menu, key equivalent, responder chain and WebKit editor are real.
    thread_local! {
        static KEY: RefCell<Option<Retained<NSWindow>>> = const { RefCell::new(None) };
    }
    define_class!(
        // SAFETY: main-thread only, with no ivars or custom destruction.
        #[unsafe(super(NSApplication))]
        #[name = "RiverPilotTestEditApplication"]
        struct TestApplication;

        impl TestApplication {
            #[unsafe(method_id(keyWindow))]
            fn key_window(&self) -> Option<Retained<NSWindow>> {
                KEY.with_borrow(Clone::clone)
            }
        }
    );

    pub fn run() {
        let mtm = MainThreadMarker::new().unwrap();
        // SAFETY: create the singleton through our subclass before any other AppKit call.
        let ns: Retained<NSApplication> =
            unsafe { msg_send![TestApplication::class(), sharedApplication] };
        ns.setActivationPolicy(NSApplicationActivationPolicy::Prohibited);
        ns.finishLaunching();
        let app = tauri::test::mock_app();
        let application = SubmenuBuilder::new(&app, "Test").build().unwrap();
        let edit = SubmenuBuilder::new(&app, "Edit")
            .undo()
            .redo()
            .build()
            .unwrap();
        app.set_menu(
            MenuBuilder::new(&app)
                .items(&[&application, &edit])
                .build()
                .unwrap(),
        )
        .unwrap();
        let (send, moves) = mpsc::channel();
        app.listen_any("river-pilot-undo-placement", move |_| {
            send.send(()).unwrap()
        });
        let frame = NSRect::new(NSPoint::new(0., 0.), NSSize::new(400., 300.));
        // SAFETY: offscreen windows kept alive on the main thread, never closed manually.
        let window = || unsafe {
            NSWindow::initWithContentRect_styleMask_backing_defer(
                mtm.alloc(),
                frame,
                NSWindowStyleMask::Titled,
                NSBackingStoreType::Buffered,
                false,
            )
        };
        let main = window();
        let undo = EditMenu::new(edit.clone(), Retained::as_ptr(&main).cast());
        let child = window();
        unsafe { main.addChildWindow_ordered(&child, NSWindowOrderingMode::Above) };
        let config = webview_configuration(None).unwrap();
        let page = unsafe { WKWebView::initWithFrame_configuration(mtm.alloc(), frame, &config) };
        child.setContentView(Some(&page));
        let focus = |window: &Retained<NSWindow>| {
            KEY.set(Some(window.clone()));
            undo.update(None).unwrap();
        };
        focus(&main);
        undo.update(Some(true)).unwrap();
        assert!(edit.get("undo-placement").is_some());
        focus(&child);
        assert!(edit.get("undo-placement").is_none());
        // A delayed update from the main document cannot steal the key back.
        undo.update(Some(true)).unwrap();
        assert!(edit.get("undo-placement").is_none());
        assert!(child.makeFirstResponder(Some(&page)));
        let html = NSString::from_str(
            r#"<input oninput="document.title = this.value || 'empty'"><script>
            document.querySelector('input').focus();
            document.execCommand('insertText', false, 'typed');
        </script>"#,
        );
        let wait_for = |title: &str| {
            let until = Instant::now() + Duration::from_secs(10);
            while !unsafe { page.title() }.is_some_and(|text| text.to_string() == title) {
                assert!(
                    Instant::now() < until,
                    "waiting for the page to report {title}"
                );
                NSRunLoop::currentRunLoop()
                    .runUntilDate(&NSDate::dateWithTimeIntervalSinceNow(0.01));
            }
        };
        let z = NSString::from_str("z");
        let key = NSEvent::keyEventWithType_location_modifierFlags_timestamp_windowNumber_context_characters_charactersIgnoringModifiers_isARepeat_keyCode(
            NSEventType::KeyDown, NSPoint::new(0., 0.), NSEventModifierFlags::Command, 0., child.windowNumber(), None, &z, &z, false, 6,
        ).unwrap();
        for queued in [false, true] {
            unsafe { page.loadHTMLString_baseURL(&html, None) };
            wait_for("typed");
            if queued {
                // A placement menu event queued just before the window changed.
                undo.dispatch().unwrap();
            } else {
                assert!(ns.mainMenu().unwrap().performKeyEquivalent(&key));
            }
            wait_for("empty");
            assert!(moves.try_recv().is_err());
        }
        focus(&main);
        assert!(edit.get("undo-placement").is_some());
        undo.dispatch().unwrap();
        moves.try_recv().unwrap();
        undo.update(Some(false)).unwrap();
        assert!(edit.get("undo-placement").is_none());
        KEY.set(None);
    }
}
