use tauri::webview::NewWindowResponse;
use tauri::{Manager, Url, WebviewUrl, WebviewWindowBuilder};
use tauri_plugin_opener::OpenerExt;
use tauri_plugin_shell::ShellExt;
use tauri_plugin_shell::process::CommandChild;
use std::sync::Mutex;
use std::time::Duration;
use std::sync::atomic::{AtomicBool, Ordering};
mod backend_cache;
#[cfg(feature = "desktop-updater")]
mod updater;
#[cfg(any(feature = "desktop-updater", test))]
mod update_flow;

const BACKEND_PORT: u16 = 4000;
const MAX_RETRIES: u32 = 120; // 2 minutes max wait
const RETRY_DELAY_MS: u64 = 500;

/// How long app exit waits for the backend to stop after asking it to shut down.
const SHUTDOWN_TIMEOUT: Duration = Duration::from_secs(5);
const SHUTDOWN_POLL_INTERVAL: Duration = Duration::from_millis(100);

/// Polls `done` every `interval` until it returns true or `timeout` passes.
/// Returns whether `done` returned true.
fn wait_until(timeout: Duration, interval: Duration, mut done: impl FnMut() -> bool) -> bool {
    let deadline = std::time::Instant::now() + timeout;
    loop {
        if done() {
            return true;
        }
        if std::time::Instant::now() >= deadline {
            return false;
        }
        std::thread::sleep(interval);
    }
}

/// State to hold the backend sidecar process handle for cleanup on exit
struct BackendProcess(Mutex<Option<CommandChild>>);
struct BackendExited(AtomicBool);

/// Check if the backend is fully ready (migrations complete) by checking health endpoint
fn check_backend_ready() -> Result<bool, String> {
    let url = format!("http://localhost:{}/api/health", BACKEND_PORT);
    match reqwest::blocking::get(&url) {
        Ok(response) => {
            if response.status().is_success() {
                Ok(true)
            } else {
                // Server is up but not ready (e.g., migrations running)
                Ok(false)
            }
        }
        Err(_) => {
            // Server not yet responding
            Ok(false)
        }
    }
}

/// Whether a URL points outside the app and should open in the system browser.
/// Non-web schemes (about:, data:, blob:) stay in the webview.
fn is_external_url(url: &Url) -> bool {
    if !matches!(url.scheme(), "http" | "https") {
        return false;
    }

    let is_backend = matches!(url.host_str(), Some("localhost" | "127.0.0.1"))
        && url.port_or_known_default() == Some(BACKEND_PORT);

    !is_backend
}

/// Hand an external URL to the system browser
fn open_external(handle: &tauri::AppHandle, url: &Url) {
    if let Err(e) = handle.opener().open_url(url.as_str(), None::<&str>) {
        eprintln!("Failed to open {} in browser: {}", url, e);
    }
}

/// Wait for the backend to become fully ready
fn wait_for_backend(handle: &tauri::AppHandle) -> bool {
    // Get the splash window to update status
    let splash_window = handle.get_webview_window("splash");

    for attempt in 1..=MAX_RETRIES {
        match check_backend_ready() {
            Ok(true) => {
                println!("Backend ready after {} attempts", attempt);
                return true;
            }
            Ok(false) => {
                // Update splash screen status
                if let Some(ref window) = splash_window {
                    let status = if attempt < 10 {
                        "Starting Trenino"
                    } else if attempt < 30 {
                        "Running database migrations..."
                    } else {
                        "Almost ready..."
                    };
                    let _ = window.eval(&format!(
                        "document.getElementById('status').textContent = '{}'",
                        status
                    ));
                }
            }
            Err(e) => {
                eprintln!("Health check error: {}", e);
            }
        }

        println!("Waiting for backend... attempt {}/{}", attempt, MAX_RETRIES);
        std::thread::sleep(Duration::from_millis(RETRY_DELAY_MS));
    }
    false
}

/// WebKitGTK's DMABUF renderer draws an empty window on many GPU/driver stacks,
/// notably when the AppImage's bundled WebKitGTK meets a newer host Mesa or the
/// NVIDIA driver (issue #195). Turn it off unless the user chose a value.
#[cfg(target_os = "linux")]
fn configure_webkit_renderer() {
    if std::env::var_os("WEBKIT_DISABLE_DMABUF_RENDERER").is_none() {
        std::env::set_var("WEBKIT_DISABLE_DMABUF_RENDERER", "1");
    }
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    // Must run before GTK/WebKit initialise, while the process is single-threaded.
    #[cfg(target_os = "linux")]
    configure_webkit_renderer();

    tauri::Builder::default()
        .plugin(tauri_plugin_opener::init())
        .plugin(tauri_plugin_shell::init())
        .manage(BackendProcess(Mutex::new(None)))
        .manage(BackendExited(AtomicBool::new(false)))
        .setup(|app| {
            #[cfg(feature = "desktop-updater")]
            updater::setup(app)?;
            let handle = app.handle().clone();

            // Create splash screen window first
            let splash_html = include_str!("../splash.html");
            let splash_url = format!("data:text/html,{}", urlencoding::encode(splash_html));

            let splash_window = WebviewWindowBuilder::new(
                &handle,
                "splash",
                WebviewUrl::External(splash_url.parse().unwrap()),
            )
            .title("Trenino")
            .inner_size(400.0, 300.0)
            .resizable(false)
            .decorations(false)
            .center()
            .build()
            .expect("Failed to create splash window");

            // Spawn the Elixir backend as a sidecar process
            let sidecar = match handle.shell().sidecar("trenino_backend") {
                Ok(cmd) => cmd,
                Err(e) => {
                    eprintln!("Failed to create sidecar command: {}", e);
                    return Err(Box::new(e));
                }
            };

            // Resolve the directory containing this executable. The Elixir backend
            // uses APP_PATH to locate bundled sidecars (avrdude, keystroke), which
            // Tauri places next to the main executable, and resources such as
            // avrdude.conf, which it places under the resource directory.
            let app_dir = std::env::current_exe()
                .ok()
                .and_then(|p| p.parent().map(|d| d.to_string_lossy().into_owned()))
                .unwrap_or_default();

            let backend_path = std::path::Path::new(&app_dir)
                .join(format!("trenino_backend{}", std::env::consts::EXE_SUFFIX));
            let backend_cache_dir =
                backend_cache::directory(&backend_path, &backend_cache::cache_root(&handle)?)?;

            let (mut rx, child) = match sidecar
                // Burrito invokes Elixir's CLI, which otherwise exits after boot.
                .args(["--no-halt"])
                .env("PORT", BACKEND_PORT.to_string())
                .env("MIX_ENV", "prod")
                .env("BURRITO", "1")
                .env("TRENINO_DESKTOP_INSTALL_DIR", backend_cache_dir)
                .env("APP_PATH", app_dir)
                .env(
                    "TRENINO_DISTRIBUTION",
                    if cfg!(feature = "desktop-updater") {
                        "tauri-updater"
                    } else {
                        "direct"
                    },
                )
                .spawn()
            {
                Ok(result) => result,
                Err(e) => {
                    eprintln!("Failed to spawn backend sidecar: {}", e);
                    return Err(Box::new(e));
                }
            };

            // Store the child process handle in app state for cleanup on exit
            let backend_state: tauri::State<BackendProcess> = app.state();
            *backend_state.0.lock().unwrap() = Some(child);
            let exit_handle = handle.clone();
            tauri::async_runtime::spawn(async move {
                while let Some(event) = rx.recv().await {
                    if matches!(event, tauri_plugin_shell::process::CommandEvent::Terminated(_)) {
                        exit_handle.state::<BackendExited>().0.store(true, Ordering::SeqCst);
                        break;
                    }
                }
            });

            // Wait for backend to be ready in a separate thread
            let splash_handle = splash_window;
            std::thread::spawn(move || {
                if wait_for_backend(&handle) {
                    // Create the main window once backend is ready
                    let url = format!("http://localhost:{}", BACKEND_PORT);
                    let new_window_handle = handle.clone();
                    let navigation_handle = handle.clone();

                    let main_window = WebviewWindowBuilder::new(
                        &handle,
                        "main",
                        WebviewUrl::External(url.parse().unwrap()),
                    )
                    // The webview can't open target="_blank" links itself, so
                    // external ones go to the system browser.
                    .on_new_window(move |url, _features| {
                        if is_external_url(&url) {
                            open_external(&new_window_handle, &url);
                            NewWindowResponse::Deny
                        } else {
                            NewWindowResponse::Allow
                        }
                    })
                    .on_navigation(move |url| {
                        if is_external_url(url) {
                            open_external(&navigation_handle, url);
                            false
                        } else {
                            true
                        }
                    })
                    .title("Trenino")
                    .inner_size(1200.0, 800.0)
                    .min_inner_size(800.0, 600.0)
                    .build()
                    .expect("Failed to create main window");

                    // Close splash and show main window
                    let _ = splash_handle.close();
                    let _ = main_window.show();
                } else {
                    eprintln!("Backend failed to start after {} attempts", MAX_RETRIES);
                    // Show error on splash screen before exiting
                    let _ = splash_handle.eval(
                        "document.getElementById('status').textContent = 'Trenino could not start. Quit and open Trenino again.';\
                         document.getElementById('status').style.color = '#FF9AA4';"
                    );
                    std::thread::sleep(Duration::from_secs(3));
                    std::process::exit(1);
                }
            });

            Ok(())
        })
        .build(tauri::generate_context!())
        .expect("Error while building trenino")
        .run(|app_handle, event| {
            if let tauri::RunEvent::ExitRequested { .. } = event {
                // Gracefully shut down the backend by calling the shutdown endpoint
                println!("App exit requested, initiating graceful backend shutdown");

                let shutdown_url = format!("http://localhost:{}/api/shutdown", BACKEND_PORT);
                let mut shutdown_succeeded = false;

                // Send POST request to shutdown endpoint
                // This tells the Elixir backend to call System.stop(0) which
                // gracefully shuts down the Erlang VM and all child processes
                match reqwest::blocking::Client::new()
                    .post(&shutdown_url)
                    .timeout(Duration::from_secs(2))
                    .send()
                {
                    Ok(response) => {
                        if response.status().is_success() {
                            println!("Backend shutdown initiated successfully");
                            shutdown_succeeded = true;
                        } else {
                            println!("Backend shutdown returned status: {}", response.status());
                        }
                    }
                    Err(e) => {
                        // Backend might already be down or unreachable
                        println!("Could not reach backend for shutdown: {}", e);
                    }
                }

                // Wait for the backend to stop before exiting: exiting closes the
                // backend's stdout/stderr pipes, and a BEAM that is still stopping
                // then fails writing its log output. If it does not stop in time,
                // or shutdown could not be requested, kill it.
                let backend_exited = shutdown_succeeded
                    && wait_until(SHUTDOWN_TIMEOUT, SHUTDOWN_POLL_INTERVAL, || {
                        app_handle
                            .try_state::<BackendExited>()
                            .is_some_and(|exited| exited.0.load(Ordering::SeqCst))
                    });

                if backend_exited {
                    println!("Backend exited");
                } else if let Some(backend_state) = app_handle.try_state::<BackendProcess>() {
                    if let Ok(mut guard) = backend_state.0.lock() {
                        if let Some(child) = guard.take() {
                            println!("Falling back to forceful process termination");
                            let _ = child.kill();
                        }
                    }
                }
            }
        });
}

#[cfg(test)]
mod tests {
    use super::*;

    fn external(url: &str) -> bool {
        is_external_url(&url.parse().unwrap())
    }

    #[test]
    fn wait_until_returns_once_the_condition_holds() {
        let mut polls = 0;
        let done = wait_until(Duration::from_secs(5), Duration::from_millis(1), || {
            polls += 1;
            polls == 3
        });
        assert!(done);
        assert_eq!(polls, 3);
    }

    #[test]
    fn wait_until_gives_up_after_the_timeout() {
        let started = std::time::Instant::now();
        let done = wait_until(Duration::from_millis(20), Duration::from_millis(5), || {
            false
        });
        assert!(!done);
        assert!(started.elapsed() >= Duration::from_millis(20));
    }

    #[test]
    fn backend_urls_stay_in_the_app() {
        assert!(!external("http://localhost:4000"));
        assert!(!external("http://localhost:4000/firmware"));
        assert!(!external("http://127.0.0.1:4000/"));
    }

    #[test]
    fn other_web_urls_are_external() {
        assert!(external(
            "https://github.com/albertorestifo/trenino/releases"
        ));
        assert!(external("http://localhost:5000/"));
        assert!(external("http://localhost/"));
    }

    #[test]
    fn webview_internal_schemes_are_not_external() {
        assert!(!external("about:blank"));
        assert!(!external("data:text/html,hi"));
    }
}
