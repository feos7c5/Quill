use std::sync::Arc;

use plist::Dictionary;
use plist_macro::{plist, plist_to_xml_string};
use reqwest::header::{HeaderMap, HeaderValue};
use rootcause::prelude::*;
use serde::de::DeserializeOwned;
use tracing::{error, warn};
use uuid::Uuid;

use crate::{
    SideloadError,
    anisette::AnisetteDataGenerator,
    auth::{
        apple_account::{AppToken, AppleAccount},
        grandslam::GrandSlam,
    },
    util::plist::PlistDataExtract,
};

pub use super::app_groups::*;
pub use super::app_ids::*;
pub use super::certificates::*;
pub use super::device_type::DeveloperDeviceType;
pub use super::devices::*;
pub use super::teams::*;
use super::connect::ConnectApi;

/// Quill patch: a session signs in either with an Apple ID (as Xcode) or with an App Store Connect API key.
#[derive(Clone)]
enum Access {
    Xcode(XcodeAccess),
    ApiKey(ConnectApi),
}

#[derive(Clone)]
struct XcodeAccess {
    token: AppToken,
    adsid: String,
    client: Arc<GrandSlam>,
    anisette_generator: AnisetteDataGenerator,
}

#[derive(Clone)]
pub struct DeveloperSession {
    access: Access,
}

impl DeveloperSession {
    pub fn new(
        token: AppToken,
        adsid: String,
        client: Arc<GrandSlam>,
        anisette_generator: AnisetteDataGenerator,
    ) -> Self {
        DeveloperSession {
            access: Access::Xcode(XcodeAccess {
                token,
                adsid,
                client,
                anisette_generator,
            }),
        }
    }

    pub fn from_api_key(api: ConnectApi) -> Self {
        DeveloperSession {
            access: Access::ApiKey(api),
        }
    }

    pub fn uses_api_key(&self) -> bool {
        matches!(self.access, Access::ApiKey(_))
    }

    /// Enables a capability such as `NETWORK_EXTENSIONS` on an app ID.
    pub async fn enable_capability(
        &mut self,
        team: &DeveloperTeam,
        app_id: &AppId,
        capability: &str,
    ) -> Result<(), Report> {
        match &mut self.access {
            Access::Xcode(xcode) => xcode.enable_capability(team, app_id, capability).await,
            Access::ApiKey(api) => api.enable_capability(&app_id.app_id_id, capability).await,
        }
    }

    pub async fn from_account(account: &mut AppleAccount) -> Result<Self, Report> {
        let token = account
            .get_app_token("xcode.auth")
            .await
            .context("Failed to get xcode token from Apple account")?;

        let spd = account
            .spd
            .as_ref()
            .ok_or_else(|| report!("SPD not available, cannot get adsid"))?;

        Ok(DeveloperSession::new(
            token,
            spd.get_string("adsid")?,
            account.grandslam_client.clone(),
            account.anisette_generator.clone(),
        ))
    }

    async fn send_dev_request_internal(
        &mut self,
        url: &str,
        body: impl Into<Option<Dictionary>>,
    ) -> Result<(Dictionary, Option<SideloadError>), Report> {
        let body = body.into().unwrap_or_else(Dictionary::new);

        let xcode = match &mut self.access {
            Access::Xcode(xcode) => xcode,
            Access::ApiKey(api) => {
                let action = url.rsplit('/').next().and_then(|n| n.split('.').next()).unwrap_or(url);
                return Ok((api.call(action, &body).await?, None));
            }
        };

        let base = plist!(dict {
            "clientId": "XABBG36SBA",
            "protocolVersion": "QH65B2",
            "requestId": Uuid::new_v4().to_string().to_uppercase(),
            "userLocale": ["en_US"],
        });

        let body = base.into_iter().chain(body.into_iter()).collect();

        let text = xcode
            .client
            .post(url)?
            .body(plist_to_xml_string(&body))
            .headers(
                xcode
                    .get_headers()
                    .await
                    .context("Failed to get anisette headers")?,
            )
            .send()
            .await?
            .error_for_status()
            .context("Developer request failed")?
            .text()
            .await
            .context("Failed to read developer request response text")?;

        let dict: Dictionary = plist::from_bytes(text.as_bytes())
            .context("Failed to parse developer request plist")?;

        // All this error handling is here to ensure that:
        // 1. We always warn/log errors from the server even if it returns the expected data
        // 2. We return server errors if the expected data is missing
        // 3. We return parsing errors if there is no server error but the expected data is missing
        let response_code = dict.get("resultCode").and_then(|v| v.as_signed_integer());
        let mut server_error: Option<SideloadError> = None;
        if let Some(code) = response_code {
            if code != 0 {
                let result_string = dict
                    .get("resultString")
                    .and_then(|v| v.as_string())
                    .unwrap_or("No error message given.");
                let user_string = dict
                    .get("userString")
                    .and_then(|v| v.as_string())
                    .unwrap_or(result_string);
                server_error = Some(SideloadError::DeveloperError(code, user_string.to_string()));

                error!(
                    "Developer request returned error code {}: {} ({})",
                    code, user_string, result_string
                );
            }
        } else {
            warn!("No resultCode in developer request response");
        }

        Ok((dict, server_error))
    }

    pub async fn send_dev_request<T: DeserializeOwned>(
        &mut self,
        url: &str,
        body: impl Into<Option<Dictionary>>,
        response_key: &str,
    ) -> Result<T, Report> {
        let (dict, server_error) = self.send_dev_request_internal(url, body).await?;

        let result: Result<T, _> = dict.get_struct(response_key);

        if result.is_err()
            && let Some(err) = server_error
        {
            bail!(err);
        }

        Ok(result.context("Failed to extract developer request result")?)
    }

    pub async fn send_dev_request_no_response(
        &mut self,
        url: &str,
        body: impl Into<Option<Dictionary>>,
    ) -> Result<Dictionary, Report> {
        let (dict, server_error) = self.send_dev_request_internal(url, body).await?;

        if let Some(err) = server_error {
            bail!(err);
        }

        Ok(dict)
    }
}

impl XcodeAccess {
    async fn get_headers(&mut self) -> Result<HeaderMap, Report> {
        let mut headers = self
            .anisette_generator
            .get_anisette_data(self.client.clone())
            .await?
            .get_header_map()?;

        headers.insert(
            "X-Apple-GS-Token",
            HeaderValue::from_str(&self.token.token)?,
        );
        headers.insert("X-Apple-I-Identity-Id", HeaderValue::from_str(&self.adsid)?);

        Ok(headers)
    }

    async fn enable_capability(
        &mut self,
        team: &DeveloperTeam,
        app_id: &AppId,
        capability: &str,
    ) -> Result<(), Report> {
        let mut headers = self.get_headers().await.context("Failed to get anisette headers")?;
        let json = HeaderValue::from_static("application/vnd.api+json");
        headers.insert("Content-Type", json.clone());
        headers.insert("Accept", json);

        let body = serde_json::json!({ "data": {
            "type": "bundleIds",
            "id": app_id.app_id_id,
            "attributes": {
                "hasExclusiveManagedCapabilities": false,
                "teamId": team.team_id,
                "bundleType": "bundle",
                "identifier": app_id.identifier,
                "seedId": team.team_id,
                "name": app_id.name,
            },
            "relationships": { "bundleIdCapabilities": { "data": [{
                "type": "bundleIdCapabilities",
                "attributes": { "settings": [], "enabled": true },
                "relationships": { "capability": { "data": { "id": capability, "type": "capabilities" } } },
            }] } },
        } });
        self.client
            .patch(&format!(
                "https://developerservices2.apple.com/services/v1/bundleIds/{}",
                app_id.app_id_id
            ))?
            .headers(headers)
            .body(body.to_string())
            .send()
            .await
            .context(format!("Failed to request {capability}"))?
            .error_for_status()
            .context(format!("Failed to enable {capability}"))?;

        Ok(())
    }
}
