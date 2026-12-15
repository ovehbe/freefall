//! Keep rendering and platform overlay handles on one dedicated thread.
//! Each command is acknowledged after it has been applied to the sandbox or committed.
use std::{thread, time::Duration};

use anyhow::{Context, Result, bail};
use serde_json::Value;
#[cfg(any(target_os = "linux", windows))]
use tokio::runtime::Handle;
use tokio::{
    sync::{mpsc, oneshot},
    time::timeout,
};

use crate::{ink::Tone, overlay::OutputTarget, protocol::Screen, sandbox::Sandbox};

/// Keep safety events distinct from labels and confirmation prompts even when
/// they have the same tone or an empty message.
#[derive(Clone, Copy, Debug)]
pub(crate) enum StatusKind {
    Message(Tone),
    SafetyCheck,
    SafetyBlocked,
    SafetyFinished,
}

impl StatusKind {
    pub fn tone(self) -> Tone {
        match self {
            Self::Message(tone) => tone,
            Self::SafetyCheck => Tone::Warning,
            Self::SafetyBlocked => Tone::Error,
            Self::SafetyFinished => Tone::Info,
        }
    }
}

pub(crate) enum Request {
    Apply(Value, oneshot::Sender<Result<u8>>),
    Status(String, StatusKind, oneshot::Sender<Result<()>>),
    Reset(oneshot::Sender<Result<()>>),
    Frame(oneshot::Sender<Result<Vec<u8>>>),
}

#[derive(Clone)]
pub struct Renderer {
    send: mpsc::Sender<Request>,
    #[cfg(target_os = "linux")]
    desktop: Option<std::sync::Arc<crate::backend::x11::Desktop>>,
}

impl Renderer {
    fn new(send: mpsc::Sender<Request>) -> Self {
        Self {
            send,
            #[cfg(target_os = "linux")]
            desktop: None,
        }
    }

    pub(crate) async fn test_overlay(&self, screen: Screen) -> Result<()> {
        #[cfg(target_os = "linux")]
        if let Some(desktop) = &self.desktop {
            // Commit the complete test to the X server in one redraw.
            let batch = crate::demo::display_samples(&desktop.layout);
            self.apply(&Value::Array(batch)).await?;
            return Ok(());
        }
        for cmd in crate::demo::sample_overlay_commands(screen) {
            self.apply(&cmd).await?;
        }
        Ok(())
    }

    pub fn sandbox(demo: bool) -> Result<Self> {
        let (send, mut requests) = mpsc::channel(8);
        thread::Builder::new()
            .name("sandbox".into())
            .spawn(move || {
                let mut sandbox = Sandbox::new(demo);
                while let Some(request) = requests.blocking_recv() {
                    match request {
                        Request::Apply(cmd, reply) => {
                            let _ = reply.send(sandbox.execute(&cmd));
                        }
                        Request::Frame(reply) => {
                            let _ = reply.send(sandbox.frame());
                        }
                        Request::Status(text, kind, reply) => {
                            sandbox.ink.set_status(text, kind.tone());
                            let _ = reply.send(Ok(()));
                        }
                        Request::Reset(reply) => {
                            sandbox = Sandbox::new(demo);
                            let _ = reply.send(Ok(()));
                        }
                    }
                }
            })?;
        Ok(Self::new(send))
    }

    #[cfg(target_os = "linux")]
    pub(crate) async fn x11(
        snapshot: std::sync::Arc<crate::backend::x11::Desktop>,
        preferences: Option<tokio::sync::watch::Sender<crate::x11_overlay::replies::Preferences>>,
        mic: bool,
    ) -> Result<Self> {
        use crate::{
            ink::Ink,
            x11_overlay::{X11Overlay, replies::Replies},
        };
        let runtime = Handle::current();
        let mut replies = preferences.map(|prefs| Replies::new(prefs, mic));
        let desktop = snapshot.clone();
        let bounds = desktop.layout.bounds;
        let screen = desktop.layout.screen;

        let (send, mut requests) = mpsc::channel(8);
        let (started, ready) = oneshot::channel();
        thread::Builder::new()
            .name("x11-overlay".into())
            .spawn(move || {
                let mut overlay = match X11Overlay::open((bounds.x, bounds.y), bounds.size()) {
                    Ok(overlay) => overlay,
                    Err(e) => {
                        let _ = started.send(Err(e));
                        return;
                    }
                };
                if started.send(Ok(())).is_err() {
                    return;
                }
                let mut ink = Ink::new(screen.width, screen.height);
                let redraw = |overlay: &mut X11Overlay, ink: &Ink| -> Result<()> {
                    desktop.check()?;
                    let mut pixels = desktop.layout.paint(ink)?;
                    desktop.check()?;
                    overlay.present(pixels.data_mut())
                };
                loop {
                    // Only poll the small handle while a reply exists. Idle renderers sleep.
                    let request = if let Some(bubble) = replies.as_mut().filter(|b| b.active()) {
                        if let Err(err) = bubble.tick(&desktop.layout) {
                            eprintln!("[OVERLAY] Reply failed: {err:#}");
                            bubble.clear();
                        }
                        match runtime.block_on(async {
                            timeout(Duration::from_millis(25), requests.recv()).await
                        }) {
                            Ok(req) => req,
                            Err(_) => continue,
                        }
                    } else {
                        requests.blocking_recv()
                    };
                    let Some(request) = request else {
                        break;
                    };
                    match request {
                        Request::Apply(cmd, reply) => {
                            let result = (|| -> Result<()> {
                                desktop.check()?;
                                if let Value::Array(batch) = &cmd {
                                    for sample in batch {
                                        ink.apply(sample)?;
                                    }
                                    redraw(&mut overlay, &ink)?;
                                    if let Some(bubble) = &mut replies {
                                        bubble.show(
                                            &desktop.layout,
                                            desktop.pointer()?,
                                            "Drag the logo to move this reply.",
                                            true,
                                        )?;
                                    }
                                    return Ok(());
                                }
                                if let Some(bubble) = &mut replies {
                                    if cmd["type"] == "computer.ink" && cmd["tool"] == "text1" {
                                        if let Some(text) = ink.caption(&cmd, &desktop.layout)? {
                                            return bubble.show(
                                                &desktop.layout,
                                                desktop.pointer()?,
                                                text,
                                                false,
                                            );
                                        }
                                        return redraw(&mut overlay, &ink);
                                    }
                                    if cmd["type"]
                                        .as_str()
                                        .is_some_and(|s| s.rsplit('.').next() == Some("clear"))
                                    {
                                        bubble.clear();
                                    }
                                }
                                ink.apply(&cmd)?;
                                redraw(&mut overlay, &ink)
                            })();
                            let _ = reply.send(result.map(|()| 0));
                        }
                        Request::Status(text, kind, reply) => {
                            let result = match (&mut replies, kind) {
                                (
                                    Some(bubble),
                                    StatusKind::SafetyCheck
                                    | StatusKind::SafetyBlocked
                                    | StatusKind::SafetyFinished,
                                ) => desktop.check().and_then(|_| {
                                    bubble.safety(&desktop.layout, desktop.pointer()?, kind, text)
                                }),
                                _ => {
                                    ink.set_status(text, kind.tone());
                                    redraw(&mut overlay, &ink)
                                }
                            };
                            let _ = reply.send(result);
                        }
                        Request::Reset(reply) => {
                            ink.reset();
                            if let Some(bubble) = &mut replies {
                                bubble.clear();
                            }
                            let _ = reply.send(overlay.hide());
                        }
                        Request::Frame(reply) => {
                            let _ = reply
                                .send(Err(anyhow::anyhow!("Use X11 screen capture for frames")));
                        }
                    }
                }
            })?;
        timeout(Duration::from_secs(4), ready)
            .await
            .context("X11 overlay startup timed out")???;
        Ok(Self {
            send,
            desktop: Some(snapshot),
        })
    }

    #[cfg(target_os = "linux")]
    pub async fn wayland(screen: Screen, target: Option<OutputTarget>) -> Result<Self> {
        let (send, requests) = mpsc::channel(8);
        let (started, ready) = oneshot::channel();
        let runtime = Handle::current();
        thread::Builder::new()
            .name("overlay".into())
            .spawn(
                move || match crate::overlay::Overlay::open(screen, target.as_ref()) {
                    Ok(overlay) => {
                        if started.send(Ok(())).is_ok()
                            && let Err(e) = runtime.block_on(overlay.run(requests))
                        {
                            eprintln!("[OVERLAY] {e:#}");
                        }
                    }
                    Err(e) => {
                        let _ = started.send(Err(e));
                    }
                },
            )?;
        timeout(Duration::from_secs(4), ready)
            .await
            .context("Overlay startup timed out")???;
        Ok(Self::new(send))
    }

    #[cfg(not(target_os = "linux"))]
    pub async fn wayland(_screen: Screen, _target: Option<OutputTarget>) -> Result<Self> {
        bail!("Wayland overlay is only supported on Linux")
    }

    #[cfg(target_os = "linux")]
    pub async fn gnome_dbus(screen: Screen, rect: Option<(i32, i32, u32, u32)>) -> Result<Self> {
        let (send, requests) = mpsc::channel(8);
        let (started, ready) = oneshot::channel();
        let runtime = Handle::current();
        thread::Builder::new()
            .name("gnome-overlay".into())
            .spawn(move || {
                match runtime.block_on(crate::gnome_overlay::GnomeOverlay::open(screen, rect)) {
                    Ok(overlay) => {
                        if started.send(Ok(())).is_ok()
                            && let Err(e) = runtime.block_on(overlay.run(requests))
                        {
                            eprintln!("[OVERLAY] {e:#}");
                        }
                    }
                    Err(e) => {
                        let _ = started.send(Err(e));
                    }
                }
            })?;
        timeout(Duration::from_secs(4), ready)
            .await
            .context("GNOME overlay startup timed out")???;
        Ok(Self::new(send))
    }

    #[cfg(not(target_os = "linux"))]
    pub async fn gnome_dbus(_screen: Screen, _rect: Option<(i32, i32, u32, u32)>) -> Result<Self> {
        bail!("GNOME overlay is only supported on Linux")
    }

    #[cfg(windows)]
    pub async fn windows(
        screen: Screen,
        offset: (i32, i32),
        dimensions: (u32, u32),
    ) -> Result<Self> {
        let (send, requests) = mpsc::channel(8);
        let (started, ready) = oneshot::channel();
        let runtime = Handle::current();
        thread::Builder::new()
            .name("overlay".into())
            .spawn(
                move || match crate::overlay::WinOverlay::open(screen, offset, dimensions) {
                    Ok(overlay) => {
                        if started.send(Ok(())).is_ok()
                            && let Err(e) = overlay.run(&runtime, requests)
                        {
                            eprintln!("[OVERLAY] {e:#}");
                        }
                    }
                    Err(e) => {
                        let _ = started.send(Err(e));
                    }
                },
            )?;
        timeout(Duration::from_secs(4), ready)
            .await
            .context("Windows overlay startup timed out")???;
        Ok(Self::new(send))
    }

    #[cfg(not(windows))]
    pub async fn windows(
        _screen: Screen,
        _offset: (i32, i32),
        _dimensions: (u32, u32),
    ) -> Result<Self> {
        bail!("Windows overlay is only supported on Windows")
    }

    async fn request<T>(
        &self,
        message: impl FnOnce(oneshot::Sender<Result<T>>) -> Request,
    ) -> Result<T> {
        timeout(Duration::from_secs(3), async {
            let (reply, wait) = oneshot::channel();
            if self.send.send(message(reply)).await.is_err() {
                bail!("Renderer unavailable");
            }
            wait.await.context("Renderer closed")?
        })
        .await
        .context("Renderer timed out")?
    }

    pub async fn apply(&self, cmd: &Value) -> Result<u8> {
        self.request(|reply| Request::Apply(cmd.clone(), reply))
            .await
    }

    pub async fn status(&self, text: &str, tone: Tone) -> Result<()> {
        self.display_status(text, StatusKind::Message(tone)).await
    }

    pub(crate) async fn display_status(&self, text: &str, kind: StatusKind) -> Result<()> {
        self.request(|reply| Request::Status(text.to_owned(), kind, reply))
            .await
    }

    pub async fn frame(&self) -> Result<Vec<u8>> {
        self.request(Request::Frame).await
    }

    pub async fn reset(&self) -> Result<()> {
        self.request(Request::Reset).await
    }
}
