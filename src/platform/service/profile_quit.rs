//! One bounded profile close at a time. AX objects never leave this worker.
use super::*;
use crate::chrome_profiles::{
    Browser, Catalog,
    quit::{Request, Step},
};
use std::sync::mpsc::{Receiver, TryRecvError};

pub(super) struct Job {
    request: Request,
    launched: f64,
    receiver: Receiver<Option<Catalog>>,
    confirmed: bool,
    next: Instant,
    restoring: bool,
}

impl Job {
    pub(super) fn start(
        service: &Service,
        request: Request,
        slow: &std::sync::mpsc::SyncSender<Slow>,
    ) -> Option<Self> {
        let app = service.apps.get(&request.pid)?;
        let (tx, receiver) = std::sync::mpsc::sync_channel(1);
        slow.try_send(Slow::Catalog(request.browser, tx)).ok()?;
        Some(Self {
            request,
            launched: app.meta.launched,
            receiver,
            confirmed: false,
            next: Instant::now(),
            restoring: false,
        })
    }

    // A missing value cancels the entire operation. Never retry an AXPress,
    // including when the application received it but its reply timed out.
    pub(super) fn advance(&mut self, service: &mut Service) -> Option<bool> {
        let now = Instant::now();
        if now >= self.request.deadline {
            return Some(false);
        }
        if now < self.next {
            return Some(true);
        }
        let job = &mut self.request;
        let app = service.apps.get(&job.pid)?;
        if !trusted()
            || !self.launched.is_finite()
            || self.launched <= 0.0
            || app.meta.launched != self.launched
            || Browser::for_bundle(&app.meta.bundle) != Some(job.browser)
        {
            return None;
        }
        if !self.confirmed {
            let catalog = match self.receiver.try_recv() {
                Ok(result) => result?,
                Err(TryRecvError::Empty) => return Some(true),
                Err(TryRecvError::Disconnected) => return None,
            };
            job.confirm(&catalog)?;
            self.confirmed = true;
        }
        let running = NSRunningApplication::runningApplicationWithProcessIdentifier(job.pid)?;
        if running.isTerminated()
            || running.launchDate()?.timeIntervalSince1970() != self.launched
            || running.bundleIdentifier()?.to_string() != app.meta.bundle
        {
            return None;
        }
        let complete = app.pending.is_none() && !app.stale && app.coverage_complete;
        match job.step(now, complete.then_some(app.last), &app.windows) {
            Step::Finish => Some(false),
            Step::Wait => {
                self.next = now + Duration::from_millis(80);
                service.queue.notify(job.pid);
                Some(true)
            }
            Step::VerifyEmpty => {
                // The scan excludes certain roles and tiny windows. Both
                // unfiltered AX and offscreen-inclusive CG must agree.
                self.next = now + Duration::from_millis(100);
                if !server_clear(job.pid)? || array(&windows(app)?).len() != 0 {
                    return Some(true);
                }
                if ipc_budget::healthy() && Instant::now() < job.deadline && !running.isTerminated()
                {
                    running.terminate().then_some(false)
                } else {
                    None
                }
            }
            Step::Close(id) => {
                let window = app.windows.get(&id)?;
                let el = service.elements.get(&id)?;
                let raw = windows(app)?;
                job.observe_count(array(&raw).len());
                // SAFETY: the worker retains both the array and the cached AX
                // control through membership, window number and tab checks.
                if !array(&raw).any(|w| unsafe { CFEqual(w, el.0) })
                    || unsafe { crate::private_api::window_id(el.0) } != Some(id)
                    || text_attr(el.0, ns_string!("AXSubrole")) != "AXStandardWindow"
                    || !job.matches(window, &text_attr(el.0, ns_string!("AXTitle")))
                {
                    return None;
                }
                if let Some(tab) = job.tab {
                    let target = service.tab_elements.get(&tab)?;
                    let group = native_tab_group(el.0)?;
                    let tabs = attr(group.0, ns_string!("AXTabs"))?;
                    // SAFETY: both the tab array and cached tab are live on this worker.
                    if !array(&tabs).any(|t| unsafe { CFEqual(t, target.element.0) }) {
                        return None;
                    }
                }
                if !ipc_budget::healthy() || Instant::now() >= job.deadline {
                    return None;
                }
                let command = if self.restoring {
                    Command::CloseRestored(id)
                } else {
                    Command::Close(id)
                };
                match execute(command, &service.elements, &service.tab_elements).ok()? {
                    Some(DeferredClose::Window(_)) => self.restoring = true,
                    Some(DeferredClose::Tab(_)) => return None,
                    None => {
                        self.restoring = false;
                        job.pressed(Instant::now());
                        service.queue.notify(job.pid);
                    }
                }
                self.next = Instant::now() + Duration::from_millis(50);
                Some(true)
            }
        }
    }
}

fn windows(app: &App) -> Option<Owned> {
    let list = attr(app.root.0, ns_string!("AXWindows"))?;
    // SAFETY: the copied list is retained here. array() alone would interpret
    // the wrong type as an empty list and clamp oversized counts.
    unsafe {
        (CFGetTypeID(list.0) == CFArrayGetTypeID()
            && (0..=MAX_PER_APP as isize).contains(&CFArrayGetCount(list.0)))
        .then_some(list)
    }
}

fn server_clear(pid: i32) -> Option<bool> {
    // SAFETY: own the Copy result for the full traversal. Include offscreen
    // windows and reject missing, malformed or truncated server information.
    let data = unsafe { Owned::from_create(CGWindowListCopyWindowInfo(16, 0)) }?;
    let list = array(&data);
    if list.len() == 0 || unsafe { CFArrayGetCount(data.0) } != list.len() as isize {
        return None;
    }
    for d in list {
        let owner = number(dict(d, ns_string!("kCGWindowOwnerPID")));
        if owner == 0 {
            return None;
        }
        if owner == i64::from(pid) && number(dict(d, ns_string!("kCGWindowLayer"))) == 0 {
            return Some(false);
        }
    }
    Some(true)
}
