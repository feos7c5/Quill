//! Quill patch: Apple's official App Store Connect API as a second way into the developer account.
//!
//! [`ConnectApi::call`] answers the same actions as Xcode's private service, in the same plist form, so signing
//! works unchanged on top of it. The API cannot create or assign app groups; those actions do nothing here.

use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

use base64::{
    Engine as _,
    engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD},
};
use plist::{Date, Dictionary, Value as Plist};
use plist_macro::plist;
use reqwest::Method;
use ring::{
    rand::SystemRandom,
    signature::{ECDSA_P256_SHA256_FIXED_SIGNING, EcdsaKeyPair},
};
use rootcause::prelude::*;
use serde_json::{Value, json};
use tracing::info;
use x509_cert::{Certificate, der::Decode};

use crate::{SideloadError, auth::grandslam::GrandSlam, util::plist::PlistDataExtract};

pub const CONNECT_URL: &str = "https://api.appstoreconnect.apple.com";
/// Apple accepts tokens of up to 20 minutes.
const TOKEN_SECONDS: u64 = 600;

#[derive(Clone)]
pub struct ConnectApi {
    client: reqwest_middleware::ClientWithMiddleware,
    base_url: String,
    key_id: String,
    issuer_id: String,
    key: Arc<EcdsaKeyPair>,
}

impl ConnectApi {
    /// `private_key` is the content of the `AuthKey_….p8` file.
    pub fn new(base_url: &str, key_id: &str, issuer_id: &str, private_key: &str) -> Result<Self, Report> {
        let base64: String = private_key.lines().map(str::trim).filter(|l| !l.starts_with("-----")).collect();
        let der = STANDARD.decode(base64).context("Invalid API key file")?;
        let key = EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &der, &SystemRandom::new())
            .map_err(|e| report!("Invalid API key file: {e}"))?;
        Ok(Self {
            client: GrandSlam::build_reqwest_client(false, None)?,
            base_url: base_url.to_string(),
            key_id: key_id.to_string(),
            issuer_id: issuer_id.to_string(),
            key: Arc::new(key),
        })
    }

    fn token(&self) -> Result<String, Report> {
        let now = SystemTime::now().duration_since(UNIX_EPOCH)?.as_secs();
        let header = json!({ "alg": "ES256", "kid": self.key_id, "typ": "JWT" });
        let claims = json!({
            "iss": self.issuer_id,
            "iat": now,
            "exp": now + TOKEN_SECONDS,
            "aud": "appstoreconnect-v1",
        });
        let text = format!(
            "{}.{}",
            URL_SAFE_NO_PAD.encode(header.to_string()),
            URL_SAFE_NO_PAD.encode(claims.to_string())
        );
        let signature = self
            .key
            .sign(&SystemRandom::new(), text.as_bytes())
            .map_err(|_| report!("The API token could not be signed"))?;
        Ok(format!("{text}.{}", URL_SAFE_NO_PAD.encode(signature)))
    }

    // MARK: Requests

    async fn send(&self, method: Method, url: &str, body: Option<Value>) -> Result<Value, Report> {
        let mut request = self.client.request(method, url).bearer_auth(self.token()?);
        if let Some(body) = body {
            request = request.header("Content-Type", "application/json").body(body.to_string());
        }
        let response = request.send().await.context("Failed to reach App Store Connect")?;
        let status = response.status();
        let text = response.text().await.context("Failed to read the App Store Connect response")?;
        if !status.is_success() {
            bail!(api_error(status.as_u16(), &text));
        }
        if text.trim().is_empty() {
            return Ok(Value::Null); // DELETE
        }
        Ok(serde_json::from_str(&text).context("Failed to parse the App Store Connect response")?)
    }

    /// All entries of a list, across its pages.
    async fn list(&self, path: &str) -> Result<Vec<Value>, Report> {
        let mut url = format!("{}/v1/{path}", self.base_url);
        let mut entries = Vec::new();
        loop {
            let mut page = self.send(Method::GET, &url, None).await?;
            if let Some(data) = page["data"].as_array_mut() {
                entries.append(data);
            }
            match page["links"]["next"].as_str() {
                // The token goes with every request, so only ever to Apple's own host.
                Some(next) if next.starts_with(&format!("{}/", self.base_url)) => url = next.to_string(),
                _ => return Ok(entries),
            }
        }
    }

    async fn create(&self, kind: &str, attributes: Value, relationships: Value) -> Result<Value, Report> {
        let mut data = json!({ "type": kind, "attributes": attributes });
        if !relationships.is_null() {
            data["relationships"] = relationships;
        }
        let url = format!("{}/v1/{kind}", self.base_url);
        let mut response = self.send(Method::POST, &url, Some(json!({ "data": data }))).await?;
        Ok(response["data"].take())
    }

    async fn delete(&self, kind: &str, id: &str) -> Result<(), Report> {
        self.send(Method::DELETE, &format!("{}/v1/{kind}/{id}", self.base_url), None).await?;
        Ok(())
    }

    // MARK: Actions

    /// Answers an action of Xcode's service (`listDevices`, `addAppId` …).
    pub async fn call(&self, action: &str, body: &Dictionary) -> Result<Dictionary, Report> {
        Ok(match action {
            "listTeams" => plist!(dict { "teams": [Plist::Dictionary(self.team().await?)] }),
            "listDevices" => {
                let devices = self.list("devices?limit=200").await?;
                plist!(dict { "devices": Plist::Array(devices.iter().map(device).collect()) })
            }
            "addDevice" => {
                let attributes = json!({
                    "name": body.get_str("name")?,
                    "udid": body.get_str("deviceNumber")?,
                    "platform": "IOS",
                });
                plist!(dict { "device": device(&self.create("devices", attributes, Value::Null).await?) })
            }
            "listAllDevelopmentCerts" => {
                let certificates = self.development_certificates().await?;
                plist!(dict { "certificates": Plist::Array(certificates.iter().map(certificate).collect::<Result<_, _>>()?) })
            }
            "submitDevelopmentCSR" => {
                let attributes = json!({ "certificateType": "DEVELOPMENT", "csrContent": body.get_str("csrContent")? });
                let created = self.create("certificates", attributes, Value::Null).await?;
                plist!(dict { "certRequest": { "certRequestId": text(&created, "id") } })
            }
            "revokeDevelopmentCert" => {
                let serial = body.get_str("serialNumber")?;
                let certificates = self.development_certificates().await?;
                let found = certificates
                    .iter()
                    .find(|c| attribute(c, "serialNumber") == serial)
                    .ok_or_else(|| report!("Certificate {serial} not found"))?;
                self.delete("certificates", &text(found, "id")).await?;
                Dictionary::new()
            }
            "listAppIds" => {
                let ids = self.list("bundleIds?limit=200").await?;
                plist!(dict { "appIds": Plist::Array(ids.iter().map(app_id).collect()) })
            }
            "addAppId" => {
                let created = self.create_bundle_id(body.get_str("identifier")?, body.get_str("name")?).await?;
                plist!(dict { "appId": app_id(&created) })
            }
            "deleteAppId" => {
                self.delete("bundleIds", body.get_str("appIdId")?).await?;
                Dictionary::new()
            }
            "downloadTeamProvisioningProfile" => {
                plist!(dict { "provisioningProfile": Plist::Dictionary(self.profile(body.get_str("appIdId")?).await?) })
            }
            // Groups assigned earlier with an Apple ID stay on the app ID and end up in the profile.
            "listApplicationGroups" => plist!(dict { "applicationGroupList": Plist::Array(Vec::new()) }),
            "addApplicationGroup" => plist!(dict {
                "applicationGroup": { "identifier": body.get_str("identifier")?, "applicationGroup": "" }
            }),
            "assignApplicationGroupToAppId" => Dictionary::new(),
            _ => bail!("{action} is not available with an API key"),
        })
    }

    pub async fn enable_capability(&self, bundle_id: &str, capability: &str) -> Result<(), Report> {
        let enabled = self.list(&format!("bundleIds/{bundle_id}/bundleIdCapabilities")).await?;
        if enabled.iter().any(|c| attribute(c, "capabilityType") == capability) {
            return Ok(());
        }
        let relationships = json!({ "bundleId": { "data": { "type": "bundleIds", "id": bundle_id } } });
        self.create("bundleIdCapabilities", json!({ "capabilityType": capability }), relationships).await?;
        Ok(())
    }

    async fn create_bundle_id(&self, identifier: &str, name: &str) -> Result<Value, Report> {
        let attributes = json!({ "identifier": identifier, "name": name, "platform": "IOS" });
        self.create("bundleIds", attributes, Value::Null).await
    }

    async fn development_certificates(&self) -> Result<Vec<Value>, Report> {
        let mut certificates = self.list("certificates?limit=200").await?;
        certificates.retain(|c| matches!(attribute(c, "certificateType"), "DEVELOPMENT" | "IOS_DEVELOPMENT"));
        Ok(certificates)
    }

    /// The API has no request for the team. Every certificate names it; without one, a new app ID does.
    async fn team(&self) -> Result<Dictionary, Report> {
        for entry in self.list("certificates?limit=200").await? {
            let Ok(der) = STANDARD.decode(attribute(&entry, "certificateContent")) else { continue };
            let Ok(certificate) = Certificate::from_der(&der) else { continue };
            // OU = team ID, O = team name
            if let Some(id) = subject(&certificate, "2.5.4.11").filter(|id| id.len() == 10) {
                let name = subject(&certificate, "2.5.4.10").unwrap_or_else(|| id.clone());
                return Ok(plist!(dict { "teamId": id, "name": name }));
            }
        }
        info!("No certificate yet, reading the team ID from a temporary app ID");
        let probe = format!("quill.team.{}", uuid::Uuid::new_v4().simple());
        let created = self.create_bundle_id(&probe, "Quill").await?;
        self.delete("bundleIds", &text(&created, "id")).await?;
        let id = attribute(&created, "seedId");
        if id.is_empty() {
            bail!("App Store Connect did not name the team");
        }
        Ok(plist!(dict { "teamId": id, "name": id }))
    }

    /// Development profile for one app ID with all development certificates and iOS devices, like Xcode's.
    /// Certificates, devices and capabilities change, so it is created anew each time; installed apps keep theirs.
    async fn profile(&self, bundle_id: &str) -> Result<Dictionary, Report> {
        let name = format!("Quill {bundle_id}");
        for old in self.list(&format!("profiles?limit=200&filter[name]={}", urlencoding::encode(&name))).await? {
            if attribute(&old, "name") == name {
                self.delete("profiles", &text(&old, "id")).await?;
            }
        }
        let mut devices = self.list("devices?limit=200").await?;
        devices.retain(|d| {
            attribute(d, "status") != "DISABLED" && matches!(attribute(d, "deviceClass"), "IPHONE" | "IPAD" | "IPOD")
        });
        let certificates = self.development_certificates().await?;
        let references = |kind: &str, entries: &[Value]| -> Value {
            json!({ "data": entries.iter().map(|e| json!({ "type": kind, "id": e["id"] })).collect::<Vec<_>>() })
        };
        let created = self
            .create(
                "profiles",
                json!({ "name": name, "profileType": "IOS_APP_DEVELOPMENT" }),
                json!({
                    "bundleId": { "data": { "type": "bundleIds", "id": bundle_id } },
                    "certificates": references("certificates", &certificates),
                    "devices": references("devices", &devices),
                }),
            )
            .await?;
        let content = STANDARD
            .decode(attribute(&created, "profileContent"))
            .context("Invalid provisioning profile")?;
        let expires = date(&created).ok_or_else(|| report!("Provisioning profile without expiration date"))?;
        Ok(plist!(dict {
            "encodedProfile": Plist::Data(content),
            "filename": format!("{}.mobileprovision", attribute(&created, "uuid")),
            "provisioningProfileId": text(&created, "id"),
            "name": attribute(&created, "name"),
            "status": attribute(&created, "profileState"),
            "type": attribute(&created, "profileType"),
            "distributionMethod": "limited",
            "UUID": attribute(&created, "uuid"),
            "dateExpire": Plist::Date(expires),
            "appIdId": bundle_id,
            "isTemplateProfile": false,
        }))
    }
}

// MARK: Conversion

fn text(entry: &Value, key: &str) -> String {
    entry[key].as_str().unwrap_or_default().to_string()
}

fn attribute<'a>(entry: &'a Value, key: &str) -> &'a str {
    entry["attributes"][key].as_str().unwrap_or_default()
}

/// Apple sends "2027-12-25T10:00:00.000+00:00", always in UTC.
fn date(entry: &Value) -> Option<Date> {
    Date::from_xml_format(&format!("{}Z", attribute(entry, "expirationDate").get(..19)?)).ok()
}

fn device(entry: &Value) -> Plist {
    Plist::Dictionary(plist!(dict {
        "deviceId": text(entry, "id"),
        "name": attribute(entry, "name"),
        "deviceNumber": attribute(entry, "udid"),
        "status": attribute(entry, "status"),
    }))
}

fn app_id(entry: &Value) -> Plist {
    Plist::Dictionary(plist!(dict {
        "appIdId": text(entry, "id"),
        "identifier": attribute(entry, "identifier"),
        "name": attribute(entry, "name"),
        // App groups cannot be managed here, so nothing needs to be enabled for them.
        "features": { "APG3427HIY": true },
    }))
}

/// Without a machine name, which the API does not know: Quill never revokes such a certificate by itself.
fn certificate(entry: &Value) -> Result<Plist, Report> {
    let content = STANDARD
        .decode(attribute(entry, "certificateContent"))
        .context("Invalid certificate")?;
    let mut dict = plist!(dict {
        "certificateId": text(entry, "id"),
        "name": attribute(entry, "name"),
        "serialNumber": attribute(entry, "serialNumber"),
        "certificatePlatform": "ios",
        "certContent": Plist::Data(content),
    });
    if let Some(expires) = date(entry) {
        dict.insert("expirationDate".into(), Plist::Date(expires));
    }
    Ok(Plist::Dictionary(dict))
}

fn subject(certificate: &Certificate, oid: &str) -> Option<String> {
    let names = certificate.tbs_certificate.subject.0.iter().flat_map(|rdn| rdn.0.iter());
    let value = names.into_iter().find(|name| name.oid.to_string() == oid)?.value.value();
    String::from_utf8(value.to_vec()).ok()
}

/// Uses the code of Xcode's service where the caller reacts to it, otherwise the HTTP status.
fn api_error(status: u16, body: &str) -> SideloadError {
    let parsed: Value = serde_json::from_str(body).unwrap_or_default();
    let error = &parsed["errors"][0];
    let code = error["code"].as_str().unwrap_or_default();
    let detail = error["detail"].as_str().or(error["title"].as_str()).unwrap_or("No error message given.");
    let lower = detail.to_lowercase();
    let number = if lower.contains("certificate") && (lower.contains("already have a current") || lower.contains("maximum")) {
        7460
    } else {
        i64::from(status)
    };
    SideloadError::DeveloperError(number, format!("{detail} {code}").trim().to_string())
}
