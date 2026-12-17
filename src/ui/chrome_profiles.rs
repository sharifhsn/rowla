//! Shared profile badges. File reads and PNG decoding stay off the UI thread.
use super::*;
use crate::chrome_profiles::{
    AVATAR_SIDE, Browser, Browsers, Catalog, MAX_PROFILES, Mode, Profile,
};
use block2::RcBlock;
use objc2_core_foundation::CFData;
use objc2_core_graphics::{
    CGBitmapInfo, CGColorRenderingIntent, CGColorSpace, CGDataProvider, CGImage, CGImageAlphaInfo,
    CGImageByteOrderInfo,
};
use std::sync::Arc;
struct Cached {
    source: Arc<Profile>,
    image: Retained<NSImage>,
}
pub(super) enum Identity {
    Profile(Arc<Profile>),
    Mode(Mode),
}
type FileWorker = (mpsc::SyncSender<Browsers>, mpsc::Receiver<Vec<Catalog>>);
#[derive(Default)]
pub(super) struct Service {
    catalogs: Vec<Catalog>,
    images: [Vec<Cached>; 4],
    /// Badges named by window titles while a browser's profile data is unreadable.
    title_images: [Vec<Cached>; 4],
    mode_images: [Option<Retained<NSImage>>; 4],
    worker: Option<FileWorker>,
    requested: Browsers,
    next: Option<Instant>,
    pending: bool,
}
impl Service {
    pub(super) fn poll(&mut self, windows: &[Window], enabled: bool) -> bool {
        let mut active = [None; 4];
        if enabled {
            for browser in windows
                .iter()
                .filter_map(|w| Browser::for_bundle(&w.bundle))
            {
                active[browser as usize] = Some(browser);
            }
        }
        let empty = active.iter().all(Option::is_none);
        let mut changed = false;
        if empty
            && (!self.catalogs.is_empty()
                || self.mode_images.iter().any(Option::is_some)
                || self.title_images.iter().any(|images| !images.is_empty()))
        {
            self.title_images = Default::default();
            self.install(vec![]);
            self.mode_images = Default::default();
            changed = true;
        }
        if let Some((_, rx)) = &self.worker
            && let Ok(catalogs) = rx.try_recv()
        {
            self.pending = false;
            if active != self.requested {
                self.next = None;
            } else if self.catalogs != catalogs {
                self.install(catalogs);
                changed = true;
            }
        }
        if (active != self.requested
            || (!empty && self.next.is_none_or(|next| Instant::now() >= next)))
            && !self.pending
        {
            if self.worker.is_none() && !empty {
                self.worker = Some(crate::chrome_profiles::native::start());
            }
            if let Some((tx, _)) = &self.worker
                && tx.try_send(active).is_ok()
            {
                self.requested = active;
                self.pending = true;
                self.next = Some(Instant::now() + Duration::from_secs(30));
            }
        }
        changed
    }
    pub(super) fn install(&mut self, catalogs: Vec<Catalog>) {
        for (browser, images) in self.images.iter_mut().enumerate() {
            let catalog = catalogs.iter().find(|c| c.browser as usize == browser);
            images.retain_mut(|cached| {
                let Some(profile) =
                    catalog.and_then(|c| c.profiles.iter().find(|p| *p == &cached.source))
                else {
                    return false;
                };
                cached.source = profile.clone();
                true
            });
            images.shrink_to_fit();
            if catalog.is_some() {
                self.title_images[browser] = Vec::new();
            }
        }
        self.catalogs = catalogs;
    }
    pub(super) fn diagnostics(&self) -> serde_json::Value {
        let profiles = self.catalogs.iter().flat_map(|c| &c.profiles);
        serde_json::json!({
            "profiles": profiles.clone().count(),
            "photos": profiles.clone().filter(|p| p.pixels.is_some()).count(),
            "pixel_bytes": profiles.filter_map(|p| p.pixels.as_ref()).map(|p| p.len()).sum::<usize>(),
            "cached_badges": self.images.iter().map(Vec::len).sum::<usize>(),
            "mode_badges": self.mode_images.iter().flatten().count(),
            "title_badges": self.title_images.iter().map(Vec::len).sum::<usize>(),
            "pending": self.pending,
        })
    }
    pub(super) fn badge(
        &mut self,
        bundle: &str,
        title: &str,
    ) -> Option<(Retained<NSImage>, Identity)> {
        let browser = Browser::for_bundle(bundle)?;
        if let Some(mode) = browser.mode(title) {
            return Some(self.mode_badge(mode));
        }
        let Some(catalog) = self.catalog(browser) else {
            return self.title_badge(browser, title);
        };
        // An unidentified window gets no badge rather than a placeholder.
        let profile = catalog.profile_for_title(title)?.clone();
        // install removes badges whose source profile changed.
        // Each browser has at most 32 profiles. Share their complete records
        // with the file worker and cache instead of copying their strings.
        let images = &mut self.images[browser as usize];
        let index = images
            .iter()
            .position(|c| c.source.folder == profile.folder)
            .unwrap_or_else(|| {
                let index = images.len();
                images.reserve_exact(1);
                images.push(Cached {
                    source: profile.clone(),
                    image: make_badge(&profile),
                });
                index
            });
        let cached = &images[index];
        Some((cached.image.clone(), Identity::Profile(profile)))
    }
    /// macOS can keep other apps out of Chrome's profile folder. Chrome's title
    /// suffix still names the profile, so show its initial in the default color.
    fn title_badge(
        &mut self,
        browser: Browser,
        title: &str,
    ) -> Option<(Retained<NSImage>, Identity)> {
        let name = browser.profile_name(title)?;
        let images = &mut self.title_images[browser as usize];
        let index = match images.iter().position(|c| c.source.name == name) {
            Some(index) => index,
            None => {
                if images.len() >= MAX_PROFILES {
                    images.remove(0);
                }
                let source = Arc::new(Profile {
                    folder: String::new(),
                    name: name.into(),
                    color: 0xff4285f4,
                    picture_file: None,
                    pixels: None,
                });
                images.push(Cached {
                    image: make_badge(&source),
                    source,
                });
                images.len() - 1
            }
        };
        let cached = &images[index];
        Some((
            cached.image.clone(),
            Identity::Profile(cached.source.clone()),
        ))
    }
    fn mode_badge(&mut self, mode: Mode) -> (Retained<NSImage>, Identity) {
        let image = self.mode_images[mode as usize].get_or_insert_with(|| make_mode_badge(mode));
        (image.clone(), Identity::Mode(mode))
    }
    pub(super) fn group_key(&self, bundle: &str, title: &str) -> Option<u8> {
        let browser = Browser::for_bundle(bundle)?;
        Some(
            self.catalog(browser)
                .and_then(|c| c.profile_index_for_title(title))
                .map_or_else(
                    || MAX_PROFILES as u8 + browser.mode(title).unwrap_or(Mode::Unknown) as u8,
                    |index| index as u8,
                ),
        )
    }
    fn catalog(&self, browser: Browser) -> Option<&Catalog> {
        self.catalogs.iter().find(|c| c.browser == browser)
    }
}
fn make_mode_badge(mode: Mode) -> Retained<NSImage> {
    let draw = RcBlock::new(move |_: NSRect| {
        NSColor::windowBackgroundColor().set();
        NSBezierPath::bezierPathWithOvalInRect(rect(0.0, 0.0, 12.0, 12.0)).fill();
        NSColor::colorWithSRGBRed_green_blue_alpha(0.22, 0.25, 0.30, 1.0).set();
        NSBezierPath::bezierPathWithOvalInRect(rect(0.75, 0.75, 10.5, 10.5)).fill();
        NSColor::whiteColor().set();
        let path = NSBezierPath::bezierPath();
        path.setLineWidth(1.1);
        path.setLineCapStyle(NSLineCapStyle::Round);
        match mode {
            Mode::Incognito => {
                path.moveToPoint(NSPoint::new(3.1, 8.0));
                path.lineToPoint(NSPoint::new(4.1, 10.0));
                path.lineToPoint(NSPoint::new(7.9, 10.0));
                path.lineToPoint(NSPoint::new(8.9, 8.0));
                path.closePath();
                path.fill();
                NSBezierPath::bezierPathWithRect(rect(2.0, 7.0, 8.0, 1.0)).fill();
                for x in [2.7, 6.9] {
                    let lens = NSBezierPath::bezierPathWithOvalInRect(rect(x, 3.2, 2.4, 2.4));
                    lens.setLineWidth(0.8);
                    lens.stroke();
                }
                NSBezierPath::bezierPathWithRect(rect(5.1, 4.1, 1.8, 0.8)).fill();
            }
            Mode::Guest => {
                NSBezierPath::bezierPathWithOvalInRect(rect(4.25, 6.4, 3.5, 3.5)).fill();
                NSBezierPath::bezierPathWithRoundedRect_xRadius_yRadius(
                    rect(2.5, 2.1, 7.0, 3.6),
                    1.8,
                    1.8,
                )
                .fill();
            }
            Mode::Isolated => {
                path.moveToPoint(NSPoint::new(3.0, 9.0));
                for (x, y) in [(6.0, 10.0), (9.0, 9.0), (9.0, 6.0), (6.0, 2.0), (3.0, 6.0)] {
                    path.lineToPoint(NSPoint::new(x, y));
                }
                path.closePath();
                path.stroke();
            }
            // Unidentified windows get no badge, so this is never drawn.
            Mode::Unknown => {}
        }
        objc2::runtime::Bool::YES
    });
    NSImage::imageWithSize_flipped_drawingHandler(NSSize::new(12.0, 12.0), false, &draw)
}
fn photo(profile: &Profile) -> Option<Retained<NSImage>> {
    let bytes = profile.pixels.as_ref()?;
    if bytes.len() != AVATAR_SIDE * AVATAR_SIDE * 4 {
        return None;
    }
    // SAFETY: the fixed-size BGRA buffer matches stride and height. CFData
    // copies it, and the provider/image retain their data after this call.
    let data = unsafe { CFData::new(None, bytes.as_ptr(), bytes.len() as isize) }?;
    let provider = CGDataProvider::with_cf_data(Some(&data))?;
    let color = CGColorSpace::new_device_rgb()?;
    let image = unsafe {
        CGImage::new(
            AVATAR_SIDE,
            AVATAR_SIDE,
            8,
            32,
            AVATAR_SIDE * 4,
            Some(&color),
            CGBitmapInfo(
                CGImageAlphaInfo::PremultipliedFirst.0 | CGImageByteOrderInfo::Order32Little.0,
            ),
            Some(&provider),
            std::ptr::null(),
            true,
            CGColorRenderingIntent::RenderingIntentDefault,
        )
    }?;
    Some(NSImage::initWithCGImage_size(
        NSImage::alloc(),
        &image,
        NSSize::new(12.0, 12.0),
    ))
}
fn make_badge(profile: &Profile) -> Retained<NSImage> {
    let picture = photo(profile);
    let color = NSColor::colorWithSRGBRed_green_blue_alpha(
        ((profile.color >> 16) & 255) as f64 / 255.0,
        ((profile.color >> 8) & 255) as f64 / 255.0,
        (profile.color & 255) as f64 / 255.0,
        1.0,
    );
    let local = profile
        .name
        .rsplit_once(" (")
        .map_or(profile.name.as_str(), |(_, local)| local);
    let initial = NSString::from_str(
        &local
            .chars()
            .find(|c| !c.is_whitespace() && !c.is_control())
            .unwrap_or('•')
            .to_uppercase()
            .take(1)
            .collect::<String>(),
    );
    // SAFETY: AppKit supplies immutable global NSString keys.
    let keys = unsafe { [NSFontAttributeName, NSForegroundColorAttributeName] };
    let attrs = objc2_foundation::NSDictionary::from_slices(
        &keys,
        &[
            NSFont::boldSystemFontOfSize(7.0).as_ref(),
            NSColor::whiteColor().as_ref(),
        ],
    );
    let draw = RcBlock::new(move |_: NSRect| {
        NSColor::windowBackgroundColor().set();
        NSBezierPath::bezierPathWithOvalInRect(rect(0.0, 0.0, 12.0, 12.0)).fill();
        color.set();
        NSBezierPath::bezierPathWithOvalInRect(rect(0.75, 0.75, 10.5, 10.5)).fill();
        NSGraphicsContext::saveGraphicsState_class();
        NSBezierPath::bezierPathWithOvalInRect(rect(1.5, 1.5, 9.0, 9.0)).addClip();
        if let Some(image) = &picture {
            image.drawInRect_fromRect_operation_fraction(
                rect(1.5, 1.5, 9.0, 9.0),
                NSRect::ZERO,
                NSCompositingOperation::SourceOver,
                1.0,
            );
        } else {
            // SAFETY: the attribute keys have their documented NSFont/NSColor
            // values. This drawing block runs in AppKit's image context.
            unsafe {
                initial.drawInRect_withAttributes(rect(3.25, 1.5, 6.5, 9.0), Some(&attrs));
            }
        }
        NSGraphicsContext::restoreGraphicsState_class();
        objc2::runtime::Bool::YES
    });
    NSImage::imageWithSize_flipped_drawingHandler(NSSize::new(12.0, 12.0), false, &draw)
}
pub(super) fn frame(button: &ActionButton) -> Option<NSRect> {
    let bounds = button.bounds();
    let width = bounds.size.width - button.ivars().reserved_width.get();
    let mut image = button
        .cell()?
        .imageRectForBounds(rect(0.0, 0.0, width, bounds.size.height));
    if image.size.width <= 0.0 || image.size.height <= 0.0 {
        let side = bounds.size.height.min(width - 2.0).min(24.0);
        let x = if button.imagePosition() == NSCellImagePosition::ImageOnly {
            (width - side) / 2.0
        } else {
            1.0
        };
        image = rect(x, (bounds.size.height - side) / 2.0, side, side);
    }
    let size = (image.size.width.min(image.size.height) * 0.5).min(12.0);
    if size < 5.0 || width < size + 2.0 {
        return None;
    }
    let x = (image.origin.x + image.size.width - size + 3.0)
        .min(width - size - 1.0)
        .max(1.0);
    let y = if button.isFlipped() {
        (image.origin.y - 3.0).max(1.0)
    } else {
        (image.origin.y + image.size.height - size + 3.0).min(bounds.size.height - size - 1.0)
    };
    Some(rect(x, y, size, size))
}
pub(super) fn draw(button: &ActionButton) {
    if let Some(image) = button.ivars().profile_badge.borrow().as_ref()
        && let Some(frame) = frame(button)
    {
        // Respect the NSButton coordinate system so the badge stays at the
        // visual top right in both flipped and unflipped native views.
        unsafe {
            image.drawInRect_fromRect_operation_fraction_respectFlipped_hints(
                frame,
                NSRect::ZERO,
                NSCompositingOperation::SourceOver,
                1.0,
                true,
                None,
            )
        };
    }
}
pub(super) fn apply(state: &Shared, button: &ActionButton, window: &Window) {
    let badge = {
        let mut s = state.borrow_mut();
        if s.config.chrome_profile_badges {
            s.profile_badges.badge(&window.bundle, &window.title)
        } else {
            None
        }
    };
    let mut current = button.ivars().profile_badge.borrow_mut();
    let image = badge.as_ref().map(|(image, _)| image);
    if current.as_ref().map(|image| std::ptr::from_ref(&**image))
        != image.map(|image| std::ptr::from_ref(&**image))
    {
        *current = image.cloned();
        NSView::setNeedsDisplay(button, true);
    }
    let (prefix, profile) = match badge.as_ref().map(|(_, identity)| identity) {
        Some(Identity::Profile(profile)) => ("\nChrome profile: ", profile.name.as_str()),
        Some(Identity::Mode(mode)) => ("\nChrome: ", mode.label()),
        None => ("", ""),
    };
    set_tooltip(
        button,
        &[
            &window.app,
            " — ",
            &window.title,
            prefix,
            profile,
            "\n⌘W closes this window. ",
            hover_close::quit_hint(window),
        ],
    );
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn refreshes_coalesce_and_obsolete_replies_cannot_restore_closed_profiles() {
        let (tx, requests) = mpsc::sync_channel(1);
        let (replies, rx) = mpsc::sync_channel(1);
        let mut service = Service {
            worker: Some((tx, rx)),
            ..Service::default()
        };
        let windows = |bundles: &[&str]| {
            bundles
                .iter()
                .map(|bundle| Window {
                    bundle: (*bundle).into(),
                    ..Window::default()
                })
                .collect::<Vec<_>>()
        };
        let catalog = |browser| Catalog {
            browser,
            profiles: vec![],
        };
        let chrome = windows(&[
            "com.google.Chrome.beta",
            "com.google.Chrome",
            "com.google.Chrome.beta",
            "org.mozilla.firefox",
        ]);
        assert!(!service.poll(&chrome, true));
        assert_eq!(
            requests.try_recv().unwrap(),
            [Some(Browser::Stable), Some(Browser::Beta), None, None]
        );
        assert!(!service.poll(&chrome, true));
        assert!(requests.try_recv().is_err());
        replies
            .send(vec![catalog(Browser::Stable), catalog(Browser::Beta)])
            .unwrap();
        assert!(service.poll(&chrome, true));
        assert_eq!(service.catalogs.len(), 2);
        assert!(!service.poll(&windows(&["com.google.Chrome.canary"]), true));
        assert_eq!(
            requests.try_recv().unwrap(),
            [None, None, None, Some(Browser::Canary)]
        );
        assert!(service.poll(&[], true));
        assert!(service.catalogs.is_empty());
        replies.send(vec![catalog(Browser::Canary)]).unwrap();
        assert!(!service.poll(&[], true));
        assert_eq!(requests.try_recv().unwrap(), [None; 4]);
        assert!(service.catalogs.is_empty());
        replies.send(vec![]).unwrap();
        assert!(!service.poll(&chrome, false));
        assert!(requests.try_recv().is_err());
    }
}
