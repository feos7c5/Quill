//! Access with an App Store Connect API key, against a small stand-in for Apple's server.

use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::{Arc, Mutex};

use base64::Engine as _;
use base64::engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD};
use isideload::dev::app_ids::AppIdsApi;
use isideload::dev::certificates::CertificatesApi;
use isideload::dev::connect::ConnectApi;
use isideload::dev::developer_session::DeveloperSession;
use isideload::dev::devices::DevicesApi;
use isideload::dev::teams::TeamsApi;
use isideload::sideload::builder::MaxCertsBehavior;
use isideload::sideload::cert_identity::{APPLE_WWDR_G3_CERTIFICATE_DER, CertificateIdentity};
use isideload::util::callbacks::MaxCertsCallbackBox;
use isideload::util::storage::InMemoryStorage;
use serde_json::{Value, json};
use x509_cert::der::{Decode, DecodePem, Encode};

const TEAM: &str = "TEAM123456";
const KINDS: [&str; 5] = ["devices", "certificates", "bundleIds", "bundleIdCapabilities", "profiles"];

struct Apple {
    entries: Mutex<Vec<Value>>,
    public_key: Vec<u8>,
}

impl Apple {
    fn start(public_key: Vec<u8>) -> (Arc<Self>, String) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let apple = Arc::new(Self { entries: Mutex::default(), public_key });
        let server = apple.clone();
        std::thread::spawn(move || listener.incoming().for_each(|stream| server.answer(stream.unwrap())));
        (apple, url)
    }

    fn answer(&self, mut stream: TcpStream) {
        let mut data = Vec::new();
        let mut chunk = [0; 4096];
        let (head, body) = loop {
            let count = stream.read(&mut chunk).unwrap();
            if count == 0 {
                return;
            }
            data.extend_from_slice(&chunk[..count]);
            let text = String::from_utf8_lossy(&data).to_string();
            let Some((head, body)) = text.split_once("\r\n\r\n") else { continue };
            let length = head
                .lines()
                .find_map(|l| l.to_lowercase().strip_prefix("content-length:").map(|v| v.trim().parse::<usize>().unwrap()))
                .unwrap_or(0);
            if body.len() >= length {
                break (head.to_string(), body.to_string());
            }
        };
        let mut line = head.lines().next().unwrap().split(' ');
        let (method, path) = (line.next().unwrap(), line.next().unwrap());
        let token = head.lines().find_map(|l| l.split_once("Bearer ")).map(|(_, t)| t.trim()).unwrap_or_default();
        let (status, answer) = if self.is_valid(token) {
            self.handle(method, path, &body)
        } else {
            (401, json!({ "errors": [{ "code": "NOT_AUTHORIZED", "detail": "Authentication credentials are missing or invalid." }] }))
        };
        let answer = if status == 204 { String::new() } else { answer.to_string() };
        write!(stream, "HTTP/1.1 {status} X\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{answer}", answer.len()).unwrap();
    }

    fn is_valid(&self, token: &str) -> bool {
        let Some((signed, signature)) = token.rsplit_once('.') else { return false };
        let (header, claims) = signed.split_once('.').unwrap();
        let decode = |part: &str| serde_json::from_slice::<Value>(&URL_SAFE_NO_PAD.decode(part).unwrap()).unwrap();
        let (header, claims) = (decode(header), decode(claims));
        ring::signature::UnparsedPublicKey::new(&ring::signature::ECDSA_P256_SHA256_FIXED, &self.public_key)
            .verify(signed.as_bytes(), &URL_SAFE_NO_PAD.decode(signature).unwrap())
            .is_ok()
            && header == json!({ "alg": "ES256", "kid": "KEY1234567", "typ": "JWT" })
            && claims["iss"] == "issuer"
            && claims["aud"] == "appstoreconnect-v1"
            && claims["exp"].as_u64().unwrap() - claims["iat"].as_u64().unwrap() <= 1200
    }

    fn handle(&self, method: &str, path: &str, body: &str) -> (u16, Value) {
        let mut entries = self.entries.lock().unwrap();
        let path = path.split('?').next().unwrap();
        let parts: Vec<&str> = path.trim_start_matches("/v1/").split('/').collect();
        match (method, parts.as_slice()) {
            ("GET", [kind]) => (200, json!({ "data": entries.iter().filter(|e| e["type"] == *kind).collect::<Vec<_>>() })),
            ("GET", ["bundleIds", id, "bundleIdCapabilities"]) => {
                let found: Vec<_> = entries
                    .iter()
                    .filter(|e| e["type"] == "bundleIdCapabilities" && e["relationships"]["bundleId"]["data"]["id"] == *id)
                    .collect();
                (200, json!({ "data": found }))
            }
            ("POST", [kind]) if KINDS.contains(kind) => {
                let mut entry = serde_json::from_str::<Value>(body).unwrap()["data"].take();
                assert_eq!(entry["type"], *kind);
                entry["id"] = json!(format!("{kind}{}", entries.len()));
                let bundle_id = entry["relationships"]["bundleId"]["data"]["id"].clone();
                let attributes = &mut entry["attributes"];
                match *kind {
                    "devices" => {
                        attributes["status"] = json!("ENABLED");
                        attributes["deviceClass"] = json!("IPHONE");
                    }
                    "bundleIds" => attributes["seedId"] = json!(TEAM),
                    "certificates" => {
                        attributes["certificateContent"] = json!(STANDARD.encode(issue(attributes["csrContent"].as_str().unwrap())));
                        attributes["serialNumber"] = json!("0A");
                        attributes["expirationDate"] = json!("2027-12-25T10:00:00.000+00:00");
                    }
                    "profiles" => {
                        let app = entries.iter().find(|e| e["id"] == bundle_id).unwrap();
                        let identifier = app["attributes"]["identifier"].as_str().unwrap();
                        attributes["profileContent"] = json!(STANDARD.encode(profile(identifier)));
                        attributes["uuid"] = json!("0000-1111");
                        attributes["profileState"] = json!("ACTIVE");
                        attributes["expirationDate"] = json!("2027-12-25T10:00:00.000+00:00");
                    }
                    _ => {}
                }
                entries.push(entry.clone());
                (201, json!({ "data": entry }))
            }
            ("DELETE", [_, id]) => {
                entries.retain(|e| e["id"] != *id);
                (204, Value::Null)
            }
            _ => (404, json!({ "errors": [{ "code": "NOT_FOUND", "detail": path }] })),
        }
    }

    fn all(&self, kind: &str) -> Vec<Value> {
        self.entries.lock().unwrap().iter().filter(|e| e["type"] == kind).cloned().collect()
    }
}

/// A certificate for the key in the request, as if issued by Apple (its signature is not valid).
fn issue(csr: &str) -> Vec<u8> {
    let request = x509_cert::request::CertReq::from_pem(csr).unwrap();
    let mut params = rcgen::CertificateParams::new(vec![]).unwrap();
    params.distinguished_name = rcgen::DistinguishedName::new();
    params.distinguished_name.push(rcgen::DnType::CommonName, "Apple Development: Test");
    params.distinguished_name.push(rcgen::DnType::OrganizationalUnitName, TEAM);
    params.distinguished_name.push(rcgen::DnType::OrganizationName, "Test Team");
    let template = params.self_signed(&rcgen::KeyPair::generate().unwrap()).unwrap();
    let mut certificate = x509_cert::Certificate::from_der(template.der()).unwrap();
    certificate.tbs_certificate.subject_public_key_info = request.info.public_key;
    let issuer = x509_cert::Certificate::from_der(APPLE_WWDR_G3_CERTIFICATE_DER).unwrap();
    certificate.tbs_certificate.issuer = issuer.tbs_certificate.subject;
    certificate.to_der().unwrap()
}

fn der(tag: u8, content: &[u8]) -> Vec<u8> {
    let length = content.len();
    let mut out = vec![tag];
    if length < 128 {
        out.push(length as u8);
    } else {
        out.extend([0x82, (length >> 8) as u8, length as u8]);
    }
    out.extend(content);
    out
}

/// An unsigned provisioning profile: CMS SignedData around the property list.
fn profile(identifier: &str) -> Vec<u8> {
    let mut plist = Vec::new();
    plist::to_writer_xml(&mut plist, &json!({
        "TeamIdentifier": [TEAM],
        "Entitlements": {
            "application-identifier": format!("{TEAM}.{identifier}"),
            "com.apple.developer.team-identifier": TEAM,
            "get-task-allow": true,
        },
    })).unwrap();
    let content = [&[6, 9, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 1, 7, 1][..], &der(0xa0, &der(4, &plist))].concat();
    let signed = [&[2, 1, 1, 0x31, 0][..], &der(0x30, &content), &[0x31, 0]].concat();
    der(0x30, &[&[6, 9, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 1, 7, 2][..], &der(0xa0, &der(0x30, &signed))].concat())
}

fn session() -> (Arc<Apple>, DeveloperSession, String) {
    let _ = rustls::crypto::ring::default_provider().install_default();
    let key = rcgen::KeyPair::generate().unwrap();
    let (apple, url) = Apple::start(key.public_key_raw().to_vec());
    let api = ConnectApi::new(&url, "KEY1234567", "issuer", &key.serialize_pem()).unwrap();
    (apple, DeveloperSession::from_api_key(api), url)
}

async fn identity(session: &mut DeveloperSession, storage: &InMemoryStorage) -> CertificateIdentity {
    let team = session.list_teams().await.unwrap().remove(0);
    CertificateIdentity::retrieve("Quill", "me", session, &team, storage, &MaxCertsBehavior::<MaxCertsCallbackBox>::Error)
        .await
        .unwrap()
}

#[tokio::test]
async fn covers_everything_signing_needs() {
    let (apple, mut session, _) = session();

    // Without a certificate the team comes from a temporary app ID, afterwards from the certificate.
    let team = session.list_teams().await.unwrap().remove(0);
    assert_eq!(team.team_id, TEAM);
    assert!(apple.all("bundleIds").is_empty());
    let storage = InMemoryStorage::new();
    let first = identity(&mut session, &storage).await;
    let second = identity(&mut session, &storage).await;
    assert_eq!(first.certificate, second.certificate);
    assert_eq!(apple.all("certificates").len(), 1);
    assert_eq!(session.list_teams().await.unwrap()[0].name.as_deref(), Some("Test Team"));

    for _ in 0..2 {
        session.ensure_device_registered(&team, "iPhone", "UDID-1", None).await.unwrap();
    }
    assert_eq!(apple.all("devices").len(), 1);

    session.add_app_id(&team, "Quill", "com.example.quill", None).await.unwrap();
    let app_id = session.list_app_ids(&team, None).await.unwrap().app_ids.remove(0);
    for _ in 0..2 {
        session.enable_capability(&team, &app_id, "NETWORK_EXTENSIONS").await.unwrap();
        session.download_team_provisioning_profile(&team, &app_id, None).await.unwrap();
    }
    assert_eq!(apple.all("bundleIdCapabilities").len(), 1);
    let profiles = apple.all("profiles");
    assert_eq!(profiles.len(), 1);
    assert_eq!(profiles[0]["relationships"]["devices"]["data"].as_array().unwrap().len(), 1);
    assert_eq!(profiles[0]["relationships"]["certificates"]["data"].as_array().unwrap().len(), 1);

    session.revoke_development_cert(&team, "0A", None).await.unwrap();
    session.delete_app_id(&team, &app_id.app_id_id, None).await.unwrap();
    assert!(apple.all("certificates").is_empty() && apple.all("bundleIds").is_empty());
}

#[tokio::test]
async fn reports_a_wrong_key() {
    let (_, _, url) = session();
    let other = rcgen::KeyPair::generate().unwrap();
    let api = ConnectApi::new(&url, "KEY1234567", "issuer", &other.serialize_pem()).unwrap();
    let error = DeveloperSession::from_api_key(api).list_teams().await.unwrap_err().to_string();
    assert!(error.contains("Developer error 401"), "{error}");
    assert!(ConnectApi::new(&url, "KEY1234567", "issuer", "no key").is_err());
}
