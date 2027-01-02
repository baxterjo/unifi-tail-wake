use std::{
    io,
    net::Ipv4Addr,
    sync::{Arc, Barrier, Mutex},
    time::{Duration, Instant},
};

use axum::{
    body::{Body, to_bytes},
    http::{Request, StatusCode},
};
use tail_wake::{
    config,
    domain::{
        models::{Caller, Host, WakeError},
        ports::{Clock, PacketSender, WakeService},
        service::Service,
    },
    inbound::http,
};
use tower::ServiceExt;

const HOSTS: &str = r#"
[[hosts]]
alias = "cachyos"
mac = "02:12:34:56:78:9a"
subnet = "192.168.1.0/24"
broadcast = "192.168.1.255"
allowed_users = ["operator@example.com"]
[[hosts]]
alias = "lab"
mac = "02:00:2a:4b:6d:01"
subnet = "192.168.4.0/24"
broadcast = "192.168.4.255"
port = 7
"#;

#[derive(Clone)]
struct FakeClock(Arc<Mutex<Instant>>);
impl FakeClock {
    /// Advances the test clock by `seconds` without sleeping.
    fn advance(&self, seconds: u64) {
        *self.0.lock().unwrap() += Duration::from_secs(seconds);
    }
}
impl Clock for FakeClock {
    /// Reads the current simulated time.
    fn now(&self) -> Instant {
        *self.0.lock().unwrap()
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct Datagram(Ipv4Addr, u16, [u8; 102]);
#[derive(Clone, Default)]
struct Recorder {
    sent: Arc<Mutex<Vec<Datagram>>>,
    fail: bool,
}
impl PacketSender for Recorder {
    /// Records `packet` and the destination from `host` unless failure is enabled.
    fn send(&self, host: &Host, packet: &[u8; 102]) -> io::Result<()> {
        if self.fail {
            return Err(io::Error::other("injected failure"));
        }
        self.sent
            .lock()
            .unwrap()
            .push(Datagram(host.broadcast, host.port, *packet));
        Ok(())
    }
}
/// Creates the service with a shared recorder and controllable clock.
fn fixture() -> (Service<Recorder, FakeClock>, Recorder, FakeClock) {
    let clock = FakeClock(Arc::new(Mutex::new(Instant::now())));
    let recorder = Recorder::default();
    (
        Service::new(
            config::parse(HOSTS).unwrap().hosts,
            recorder.clone(),
            clock.clone(),
        ),
        recorder,
        clock,
    )
}

/// Checks the complete payload and destination on both test subnets.
#[test]
fn exact_packets_and_subnet_destinations() {
    let (service, recorder, _) = fixture();
    service
        .wake("cachyos", Caller::User("operator@example.com"))
        .unwrap();
    service.wake("lab", Caller::Unidentified).unwrap();
    let sent = recorder.sent.lock().unwrap();
    for (packet, addr, port, mac) in [
        (
            &sent[0],
            [192, 168, 1, 255],
            9,
            [0x02, 0x12, 0x34, 0x56, 0x78, 0x9a],
        ),
        (&sent[1], [192, 168, 4, 255], 7, [2, 0, 0x2a, 0x4b, 0x6d, 1]),
    ] {
        assert_eq!((packet.0, packet.1), (Ipv4Addr::from(addr), port));
        assert_eq!(&packet.2[..6], &[0xff; 6]);
        assert!(packet.2[6..].chunks_exact(6).all(|chunk| chunk == mac));
    }
    assert_eq!(sent.len(), 2);
}

/// Checks the default and an explicit HTTPS Serve port.
#[test]
fn chooses_serve_port_from_config() {
    assert_eq!(config::parse(HOSTS).unwrap().serve_port, 8443);
    let custom = format!("serve_port = 9443\n{HOSTS}");
    assert_eq!(config::parse(&custom).unwrap().serve_port, 9443);
}

/// Checks that a malformed host invalidates the whole configuration.
#[test]
fn checks_configuration_as_a_whole() {
    for config in [
        format!("serve_port = 0\n{HOSTS}"),
        format!("serve_port = 8787\n{HOSTS}"),
        format!("serve_port = 65536\n{HOSTS}"),
        HOSTS.replace("192.168.1.255", "192.168.1.254"),
        HOSTS.replace("192.168.1.0/24", "192.168.1.5/24"),
        HOSTS.replace("02:12:34:56:78:9a", "ff:ff:ff:ff:ff:ff"),
        HOSTS.replace("02:12:34:56:78:9a", "+1:12:34:56:78:9a"),
        HOSTS.replace("\"lab\"", "\"cachyos\""),
        HOSTS.replace("port = 7", "port = 0"),
        HOSTS.replace("port = 7", "destination = 7"),
        HOSTS.replace("[\"operator@example.com\"]", "[]"),
    ] {
        assert!(config::parse(&config).is_err(), "{config}");
    }
}

/// Checks that concurrent sends reserve one slot until its cooldown expires.
#[test]
fn limits_are_atomic_and_expire() {
    let (service, recorder, clock) = fixture();
    let barrier = Arc::new(Barrier::new(16));
    let threads: Vec<_> = (0..16)
        .map(|_| {
            let (service, barrier) = (service.clone(), barrier.clone());
            std::thread::spawn(move || {
                barrier.wait();
                service.wake("lab", Caller::Unidentified)
            })
        })
        .collect();
    let results: Vec<_> = threads
        .into_iter()
        .map(|thread| thread.join().unwrap())
        .collect();
    assert_eq!(results.iter().filter(|result| result.is_ok()).count(), 1);
    assert!(
        results
            .iter()
            .filter(|result| result.is_err())
            .all(|result| matches!(result, Err(WakeError::Limited(_))))
    );
    assert_eq!(recorder.sent.lock().unwrap().len(), 1);
    clock.advance(30);
    service.wake("lab", Caller::Unidentified).unwrap();
    assert_eq!(recorder.sent.lock().unwrap().len(), 2);
}

/// Verifies that different aliases share the same global limit.
#[test]
fn global_limit_spans_aliases() {
    let (_, recorder, clock) = fixture();
    let template = config::parse(HOSTS).unwrap().hosts.remove("lab").unwrap();
    let hosts = (0..11)
        .map(|i| (format!("host-{i}"), template.clone()))
        .collect();
    let service = Service::new(hosts, recorder.clone(), clock.clone());
    for i in 0..10 {
        service
            .wake(&format!("host-{i}"), Caller::Unidentified)
            .unwrap();
    }
    assert!(matches!(
        service.wake("host-10", Caller::Unidentified),
        Err(WakeError::Limited(_))
    ));
    assert_eq!(recorder.sent.lock().unwrap().len(), 10);
    clock.advance(60);
    service.wake("host-10", Caller::Unidentified).unwrap();
}

/// Prepares a test request with the supplied `method` and `uri`.
fn request(method: &str, uri: &str) -> axum::http::request::Builder {
    Request::builder().method(method).uri(uri)
}

/// Checks that only an authorized, well-formed request sends a datagram.
#[tokio::test]
async fn http_rejects_without_sending_and_returns_sent_after_udp() {
    let (service, recorder, _) = fixture();
    let router = http::router(service);
    for (request, expected) in [
        (
            request("GET", "/v1/wake/lab").body(Body::empty()),
            StatusCode::METHOD_NOT_ALLOWED,
        ),
        (
            request("POST", "/v1/wake/lab").body(Body::empty()),
            StatusCode::BAD_REQUEST,
        ),
        (
            request("POST", "/v1/wake/lab")
                .header("x-wake", "1")
                .header("x-wake", "1")
                .body(Body::empty()),
            StatusCode::BAD_REQUEST,
        ),
        (
            request("POST", "/v1/wake/lab")
                .header("x-wake", "1")
                .body(Body::from("payload")),
            StatusCode::BAD_REQUEST,
        ),
        (
            request("POST", "/v1/wake/%6cab")
                .header("x-wake", "1")
                .body(Body::empty()),
            StatusCode::BAD_REQUEST,
        ),
        (
            request("POST", "/v1/wake/lab?mac=other")
                .header("x-wake", "1")
                .body(Body::empty()),
            StatusCode::BAD_REQUEST,
        ),
        (
            request("POST", "/v1/wake/unknown")
                .header("x-wake", "1")
                .body(Body::empty()),
            StatusCode::NOT_FOUND,
        ),
        (
            request("POST", "/v1/wake/cachyos")
                .header("x-wake", "1")
                .body(Body::empty()),
            StatusCode::FORBIDDEN,
        ),
        (
            request("POST", "/v1/wake/cachyos")
                .header("x-wake", "1")
                .header("tailscale-user-login", "other@example.com")
                .body(Body::empty()),
            StatusCode::FORBIDDEN,
        ),
        (
            request("POST", "/v1/wake/cachyos")
                .header("x-wake", "1")
                .header("tailscale-user-login", "operator@example.com")
                .header("tailscale-user-login", "operator@example.com")
                .body(Body::empty()),
            StatusCode::FORBIDDEN,
        ),
        (
            request("GET", "/healthz").body(Body::empty()),
            StatusCode::NO_CONTENT,
        ),
    ] {
        assert_eq!(
            router
                .clone()
                .oneshot(request.unwrap())
                .await
                .unwrap()
                .status(),
            expected
        );
    }
    assert!(recorder.sent.lock().unwrap().is_empty());
    let approved = || {
        request("POST", "/v1/wake/cachyos")
            .header("x-wake", "1")
            .header("tailscale-user-login", "operator@example.com")
            .body(Body::empty())
            .unwrap()
    };
    let response = router.clone().oneshot(approved()).await.unwrap();
    assert_eq!(response.status(), StatusCode::OK);
    assert_eq!(
        to_bytes(response.into_body(), 100).await.unwrap(),
        r#"{"status":"sent","alias":"cachyos"}"#
    );
    let response = router.oneshot(approved()).await.unwrap();
    assert_eq!(response.status(), StatusCode::TOO_MANY_REQUESTS);
    assert!(response.headers().contains_key("retry-after"));
    assert_eq!(recorder.sent.lock().unwrap().len(), 1);
}

/// Checks that a failed UDP send produces an HTTP service error.
#[tokio::test]
async fn http_reports_send_failure_without_claiming_success() {
    let sender = Recorder {
        fail: true,
        ..Recorder::default()
    };
    let app = http::router(Service::new(
        config::parse(HOSTS).unwrap().hosts,
        sender.clone(),
        FakeClock(Arc::new(Mutex::new(Instant::now()))),
    ));
    let req = request("POST", "/v1/wake/lab")
        .header("x-wake", "1")
        .body(Body::empty())
        .unwrap();
    assert_eq!(
        app.oneshot(req).await.unwrap().status(),
        StatusCode::SERVICE_UNAVAILABLE
    );
    assert!(sender.sent.lock().unwrap().is_empty());
}
