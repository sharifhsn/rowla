//! Hover Command-Q freezes window identities at key-down. Badge fallbacks never
//! authorize a close, and the set of targets can only shrink.
use super::{Browser, Catalog};
use crate::models::{Snapshot, Window};
use std::{
    collections::{HashMap, VecDeque},
    time::{Duration, Instant},
};

#[derive(Debug, Clone)]
struct Target {
    id: u32,
    token: u64,
    annotation: String,
}

#[derive(Debug, Clone)]
pub(crate) struct Request {
    pub browser: Browser,
    pub pid: i32,
    pub tab: Option<u64>,
    targets: VecDeque<Target>,
    pub deadline: Instant,
    can_quit: bool,
    last_press: Option<(u32, Instant)>,
}

#[derive(Debug, PartialEq)]
pub(crate) enum Step {
    Wait,
    Close(u32),
    VerifyEmpty,
    Finish,
}

impl Request {
    pub fn capture(snapshot: &Snapshot, id: u32, tab: Option<u64>) -> Option<Self> {
        let owner = snapshot.windows.iter().find(|w| w.id == id)?;
        let browser = Browser::for_bundle(&owner.bundle)?;
        if !snapshot.trusted
            || owner.pid <= 0
            || id == 0
            || tab.is_some_and(|t| t == 0 || !owner.tabs.iter().any(|v| v.id == t))
        {
            return None;
        }
        let mut targets = VecDeque::new();
        let mut can_quit = true;
        for w in snapshot.windows.iter().filter(|w| w.pid == owner.pid) {
            if w.stale
                || w.subordinate
                || w.parent_id.is_some()
                || w.control_id == 0
                || w.bundle != owner.bundle
            {
                can_quit = false;
                continue;
            }
            let Some(annotation) = annotation(browser, &w.title) else {
                can_quit = false;
                continue;
            };
            let target = Target {
                id: w.id,
                token: w.control_id,
                annotation: annotation.into(),
            };
            if w.id == id {
                targets.push_front(target);
            } else {
                targets.push_back(target);
            }
        }
        (targets.front()?.id == id).then(|| Self {
            browser,
            pid: owner.pid,
            tab,
            targets,
            can_quit,
            last_press: None,
            deadline: Instant::now() + Duration::from_secs(3),
        })
    }

    pub fn confirm(&mut self, catalog: &Catalog) -> Option<()> {
        if catalog.browser != self.browser {
            return None;
        }
        let profile = catalog.profile_for_title(&self.targets.front()?.annotation)?;
        let count = self.targets.len();
        self.targets.retain(|w| {
            catalog
                .profile_for_title(&w.annotation)
                .is_some_and(|other| other.folder == profile.folder)
        });
        self.can_quit &= count == self.targets.len();
        Some(())
    }

    pub fn observe_count(&mut self, count: usize) {
        self.can_quit &= count == self.targets.len();
    }

    pub fn pressed(&mut self, now: Instant) {
        let target = self
            .targets
            .pop_front()
            .expect("pressed the current target");
        self.last_press = Some((target.id, now));
        self.tab = None;
    }

    // A successful press can still open a confirmation dialog. Wait for
    // disappearance in a complete, newer scan before any further action.
    pub fn step(
        &self,
        now: Instant,
        complete_scan: Option<Instant>,
        windows: &HashMap<u32, Window>,
    ) -> Step {
        if now >= self.deadline || (self.targets.is_empty() && !self.can_quit) {
            return Step::Finish;
        }
        let Some(scan) = complete_scan else {
            return Step::Wait;
        };
        if let Some((id, pressed)) = self.last_press
            && (scan <= pressed || windows.contains_key(&id))
        {
            return Step::Wait;
        }
        match self.targets.front() {
            Some(target) => Step::Close(target.id),
            None if windows.is_empty() && self.last_press.is_some() => Step::VerifyEmpty,
            None => Step::Finish,
        }
    }

    pub fn matches(&self, w: &Window, live_title: &str) -> bool {
        let Some(target) = self.targets.front() else {
            return false;
        };
        w.id == target.id
            && w.control_id == target.token
            && w.pid == self.pid
            && Browser::for_bundle(&w.bundle) == Some(self.browser)
            && !w.stale
            && !w.subordinate
            && w.parent_id.is_none()
            && annotation(self.browser, &w.title) == Some(&target.annotation)
            && annotation(self.browser, live_title) == Some(&target.annotation)
    }
}

// Keep only the Chrome annotation, never the page title. Multiple markers
// make the boundary ambiguous. The badge parser is intentionally more lenient.
fn annotation(browser: Browser, title: &str) -> Option<&str> {
    let suffix = browser.suffix();
    let start = title.find(suffix)?;
    let rest = &title[start + suffix.len()..];
    if rest.contains(suffix)
        || (!rest.is_empty() && browser.profile_name(title).is_none())
        || [" (Incognito)", " (Guest)", " (Isolated)"]
            .iter()
            .any(|s| title.ends_with(s))
    {
        return None;
    }
    Some(&title[start..])
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::models::WindowTab;

    fn catalog() -> Catalog {
        super::super::parse(
            Browser::Stable,
            br#"{"profile":{"info_cache":{
            "Default":{"name":"Home"},"Profile 1":{"name":"Work"},
            "Profile 2":{"name":"Sam"},"Profile 3":{"name":"Sam"}
        }}}"#,
        )
        .unwrap()
    }

    fn snapshot() -> Snapshot {
        Snapshot {
            trusted: true,
            windows: (1..=3)
                .map(|id| Window {
                    id,
                    control_id: u64::from(id),
                    pid: 42,
                    bundle: "com.google.Chrome".into(),
                    title: "Page - Google Chrome - Work".into(),
                    minimized: id == 1,
                    hidden: id == 2,
                    on_space: id == 3,
                    ..Window::default()
                })
                .collect(),
            ..Snapshot::default()
        }
    }

    #[test]
    fn tab_targets_owner_first_then_only_confirmed_profile_even_off_space() {
        let mut s = snapshot();
        s.windows[2].tabs.push(WindowTab {
            id: 17,
            ..WindowTab::default()
        });
        for (pid, bundle, suffix) in [
            (42, "com.google.Chrome", "Home"),
            (42, "com.google.Chrome", "Sam"),
            (42, "com.google.Chrome", "Unknown"),
            (43, "com.google.Chrome", "Work"),
            (42, "com.google.Chrome.beta", "Work"),
        ] {
            s.windows.push(Window {
                id: s.windows.len() as u32 + 1,
                pid,
                bundle: bundle.into(),
                title: format!("Page - Google Chrome - {suffix}"),
                ..s.windows[0].clone()
            });
        }
        assert!(Request::capture(&s, 3, Some(18)).is_none());
        let mut job = Request::capture(&s, 3, Some(17)).unwrap();
        job.confirm(&catalog()).unwrap();
        assert_eq!(
            job.targets.iter().map(|w| w.id).collect::<Vec<_>>(),
            [3, 1, 2]
        );
        assert!(!job.can_quit);
    }

    #[test]
    fn ambiguous_private_and_stale_targets_cannot_authorize_closes() {
        let mut s = snapshot();
        for suffix in [
            "",
            " (Incognito)",
            " (Guest)",
            " (Isolated)",
            " - Sam",
            " - Unknown",
            " - Work (Incognito)",
            " - Home - Google Chrome - Work",
        ] {
            s.windows[0].title = format!("Page - Google Chrome{suffix}");
            assert_eq!(
                Request::capture(&s, 1, None).and_then(|mut job| job.confirm(&catalog())),
                None
            );
        }
        s.windows[0].title = s.windows[1].title.clone();
        s.windows[0].stale = true;
        assert!(Request::capture(&s, 1, None).is_none());
        let mut job = Request::capture(&s, 2, None).unwrap();
        job.confirm(&catalog()).unwrap();
        assert!(!job.can_quit);
        let w = &mut s.windows[1];
        assert!(job.matches(w, "Renamed - Google Chrome - Work"));
        assert!(!job.matches(w, "Page - Google Chrome - Home"));
        w.control_id += 10;
        assert!(!job.matches(w, &w.title));
    }

    #[test]
    fn delayed_closes_need_fresh_complete_scans_and_cancel_at_deadline() {
        let s = snapshot();
        let mut job = Request::capture(&s, 1, None).unwrap();
        job.confirm(&catalog()).unwrap();
        let mut live: HashMap<_, _> = s.windows.into_iter().map(|w| (w.id, w)).collect();
        let mut later = Instant::now();
        for id in 1..=3 {
            let now = later;
            later += Duration::from_millis(100);
            assert_eq!(job.step(now, Some(now), &live), Step::Close(id));
            job.observe_count(live.len());
            job.pressed(now);
            assert_eq!(job.step(later, Some(later), &live), Step::Wait);
            assert_eq!(job.step(job.deadline, Some(later), &live), Step::Finish);
            live.remove(&id);
            assert_eq!(job.step(later, None, &live), Step::Wait);
            assert_eq!(job.step(later, Some(now), &live), Step::Wait);
        }
        assert_eq!(job.step(later, Some(later), &live), Step::VerifyEmpty);
        live.insert(8, Window::default());
        assert_eq!(job.step(later, Some(later), &live), Step::Finish);
        job.observe_count(1);
        assert_eq!(job.step(later, Some(later), &HashMap::new()), Step::Finish);
    }
}
