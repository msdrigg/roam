//! The firmware-range to ECP auth key map served to attested app sessions.
//!
//! Roku TVs authenticate `ecp-session` clients with
//! `base64(SHA1(challenge + key))`. Newer firmware accepts a key that must not
//! ship in the public app or repository, so it lives in the `ECP_AUTH_KEYS`
//! secret and reaches the app only through `GET /v3/ecp/auth-keys`.

use std::{cmp::Ordering, fmt};

use anyhow::{Context, bail};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

#[derive(Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct EcpAuthKeyMap {
    pub version: u32,
    pub keys: Vec<EcpAuthKeyRange>,
}

/// One key and the firmware it applies to: `min_firmware <= version <
/// max_firmware`, with a missing bound left open. `key` is the final string
/// the client appends to the challenge, with no further transform.
#[derive(Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct EcpAuthKeyRange {
    pub min_firmware: Option<String>,
    pub max_firmware: Option<String>,
    pub key: String,
}

impl fmt::Debug for EcpAuthKeyRange {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("EcpAuthKeyRange")
            .field("min_firmware", &self.min_firmware)
            .field("max_firmware", &self.max_firmware)
            .field("key", &"<redacted>")
            .finish()
    }
}

impl fmt::Debug for EcpAuthKeyMap {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("EcpAuthKeyMap")
            .field("version", &self.version)
            .field("keys", &self.keys)
            .finish()
    }
}

/// A dotted firmware version compared numerically, with missing trailing
/// components read as zero so `14.5` and `14.5.0` are equal.
#[derive(Debug, Clone)]
struct FirmwareVersion(Vec<u64>);

impl FirmwareVersion {
    fn parse(text: &str) -> anyhow::Result<Self> {
        let parts = text
            .split('.')
            .map(|part| part.parse::<u64>())
            .collect::<Result<Vec<_>, _>>()
            .with_context(|| format!("firmware version {text:?} is not dotted numbers"))?;
        Ok(Self(parts))
    }
}

impl PartialEq for FirmwareVersion {
    fn eq(&self, other: &Self) -> bool {
        self.cmp(other) == Ordering::Equal
    }
}

impl Eq for FirmwareVersion {}

impl PartialOrd for FirmwareVersion {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl Ord for FirmwareVersion {
    fn cmp(&self, other: &Self) -> Ordering {
        let len = self.0.len().max(other.0.len());
        (0..len)
            .map(|i| {
                let a = self.0.get(i).copied().unwrap_or(0);
                let b = other.0.get(i).copied().unwrap_or(0);
                a.cmp(&b)
            })
            .find(|ordering| *ordering != Ordering::Equal)
            .unwrap_or(Ordering::Equal)
    }
}

impl EcpAuthKeyMap {
    /// Reads `ECP_AUTH_KEYS`. An unset or blank value is an empty map, so the
    /// server starts without the secret and clients keep their built-in key.
    pub fn from_env_value(value: Option<&str>) -> anyhow::Result<Self> {
        let Some(value) = value.map(str::trim).filter(|value| !value.is_empty()) else {
            return Ok(Self::default());
        };
        // serde_json's error quotes the offending input, which here is a secret.
        let map: Self = serde_json::from_str(value).map_err(|err| {
            anyhow::anyhow!(
                "ECP_AUTH_KEYS is not valid JSON of the form \
                 {{\"version\": 1, \"keys\": [{{\"min_firmware\": \"14.5\", \"max_firmware\": null, \"key\": \"...\"}}]}} \
                 (line {}, column {}, {:?})",
                err.line(),
                err.column(),
                err.classify()
            )
        })?;
        map.validate()?;
        Ok(map)
    }

    fn validate(&self) -> anyhow::Result<()> {
        let mut ranges = Vec::with_capacity(self.keys.len());
        for (index, entry) in self.keys.iter().enumerate() {
            if entry.key.is_empty() || !entry.key.chars().all(|c| c.is_ascii_graphic()) {
                bail!(
                    "ECP_AUTH_KEYS entry {index} has an empty key or one with non-printable characters"
                );
            }
            let min = entry
                .min_firmware
                .as_deref()
                .map(FirmwareVersion::parse)
                .transpose()
                .with_context(|| format!("ECP_AUTH_KEYS entry {index} min_firmware"))?;
            let max = entry
                .max_firmware
                .as_deref()
                .map(FirmwareVersion::parse)
                .transpose()
                .with_context(|| format!("ECP_AUTH_KEYS entry {index} max_firmware"))?;
            if let (Some(min), Some(max)) = (&min, &max)
                && min >= max
            {
                bail!("ECP_AUTH_KEYS entry {index} has min_firmware >= max_firmware");
            }
            ranges.push((index, min, max));
        }

        // Ranges must not overlap, so a TV's firmware selects at most one key.
        for (i, (a_index, a_min, a_max)) in ranges.iter().enumerate() {
            for (b_index, b_min, b_max) in &ranges[i + 1..] {
                let a_below_b =
                    matches!((a_max, b_min), (Some(a_max), Some(b_min)) if a_max <= b_min);
                let b_below_a =
                    matches!((b_max, a_min), (Some(b_max), Some(a_min)) if b_max <= a_min);
                if !a_below_b && !b_below_a {
                    bail!(
                        "ECP_AUTH_KEYS entries {a_index} and {b_index} have overlapping firmware ranges"
                    );
                }
            }
        }
        Ok(())
    }
}

impl EcpAuthKeyMap {
    /// The map a caller gets when it is not genuinely attested: the same
    /// version and ranges, with each key replaced by a GUID derived from
    /// `HMAC-SHA256(secret, caller_id || range index)`. Stable per caller and
    /// secret, and computed without reading any real key.
    pub fn decoy(&self, secret: &[u8], caller_id: &str) -> Self {
        let keys = self
            .keys
            .iter()
            .enumerate()
            .map(|(index, range)| EcpAuthKeyRange {
                min_firmware: range.min_firmware.clone(),
                max_firmware: range.max_firmware.clone(),
                key: guid(&hmac_sha256(
                    secret,
                    format!("ecp-decoy\0{caller_id}\0{index}").as_bytes(),
                )),
            })
            .collect();
        Self {
            version: self.version,
            keys,
        }
    }
}

/// RFC 2104 HMAC over SHA-256.
fn hmac_sha256(key: &[u8], message: &[u8]) -> Vec<u8> {
    const BLOCK: usize = 64;
    let mut block = [0u8; BLOCK];
    if key.len() > BLOCK {
        let digest = Sha256::digest(key);
        block[..digest.len()].copy_from_slice(&digest);
    } else {
        block[..key.len()].copy_from_slice(key);
    }
    let pad = |byte: u8| block.map(|b| b ^ byte);
    let mut inner = Sha256::new();
    inner.update(pad(0x36));
    inner.update(message);
    let inner = inner.finalize();
    let mut outer = Sha256::new();
    outer.update(pad(0x5c));
    outer.update(inner);
    outer.finalize().to_vec()
}

/// Uppercase `8-4-4-4-12` hex from the first 16 bytes.
fn guid(bytes: &[u8]) -> String {
    let hex: String = bytes[..16].iter().map(|b| format!("{b:02X}")).collect();
    format!(
        "{}-{}-{}-{}-{}",
        &hex[0..8],
        &hex[8..12],
        &hex[12..16],
        &hex[16..20],
        &hex[20..32]
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unset_or_blank_is_an_empty_map() {
        assert_eq!(
            EcpAuthKeyMap::from_env_value(None).unwrap(),
            EcpAuthKeyMap::default()
        );
        assert!(
            EcpAuthKeyMap::from_env_value(Some("  "))
                .unwrap()
                .keys
                .is_empty()
        );
    }

    #[test]
    fn a_well_formed_map_parses() {
        let map = EcpAuthKeyMap::from_env_value(Some(
            r#"{"version": 2, "keys": [
                {"min_firmware": null, "max_firmware": "14.5", "key": "FAKE-OLD-KEY"},
                {"min_firmware": "14.5", "max_firmware": null, "key": "FAKE-NEW-KEY"}
            ]}"#,
        ))
        .unwrap();
        assert_eq!(map.version, 2);
        assert_eq!(map.keys.len(), 2);
        assert_eq!(map.keys[1].min_firmware.as_deref(), Some("14.5"));
    }

    #[test]
    fn malformed_json_fails_without_echoing_the_secret() {
        let err =
            EcpAuthKeyMap::from_env_value(Some(r#"{"version": 1, "keys": [{"key": "FAKE-SECRET""#))
                .unwrap_err()
                .to_string();
        assert!(err.contains("ECP_AUTH_KEYS is not valid JSON"), "{err}");
        assert!(!err.contains("FAKE-SECRET"), "{err}");
    }

    #[test]
    fn bad_entries_are_refused() {
        for (value, expected) in [
            (
                r#"{"version": 1, "keys": [{"min_firmware": "14.x", "max_firmware": null, "key": "FAKE"}]}"#,
                "min_firmware",
            ),
            (
                r#"{"version": 1, "keys": [{"min_firmware": "15", "max_firmware": "14.5", "key": "FAKE"}]}"#,
                "min_firmware >= max_firmware",
            ),
            (
                r#"{"version": 1, "keys": [{"min_firmware": null, "max_firmware": null, "key": ""}]}"#,
                "empty key",
            ),
            (
                r#"{"version": 1, "keys": [
                    {"min_firmware": "14.5", "max_firmware": null, "key": "FAKE-A"},
                    {"min_firmware": "15.0", "max_firmware": "16.0", "key": "FAKE-B"}
                ]}"#,
                "overlapping",
            ),
            (r#"{"keys": []}"#, "not valid JSON"),
            (
                r#"{"version": 1, "keys": [], "extra": 1}"#,
                "not valid JSON",
            ),
        ] {
            let err = format!(
                "{:#}",
                EcpAuthKeyMap::from_env_value(Some(value)).unwrap_err()
            );
            assert!(err.contains(expected), "{value}: {err}");
        }
    }

    #[test]
    fn adjacent_ranges_do_not_overlap() {
        EcpAuthKeyMap::from_env_value(Some(
            r#"{"version": 1, "keys": [
                {"min_firmware": null, "max_firmware": "14.5.0", "key": "FAKE-A"},
                {"min_firmware": "14.5", "max_firmware": null, "key": "FAKE-B"}
            ]}"#,
        ))
        .unwrap();
    }

    #[test]
    fn hmac_matches_rfc_4231_test_case_2() {
        let mac = hmac_sha256(b"Jefe", b"what do ya want for nothing?");
        assert_eq!(
            crate::auth::hex(&mac),
            "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"
        );
        let long_key = [0xaau8; 131];
        let mac = hmac_sha256(
            &long_key,
            b"Test Using Larger Than Block-Size Key - Hash Key First",
        );
        assert_eq!(
            crate::auth::hex(&mac),
            "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54"
        );
    }

    #[test]
    fn a_decoy_keeps_the_shape_and_is_stable_per_caller() {
        let real = EcpAuthKeyMap {
            version: 5,
            keys: vec![
                EcpAuthKeyRange {
                    min_firmware: None,
                    max_firmware: Some("14.5".into()),
                    key: "FAKE-REAL-A".into(),
                },
                EcpAuthKeyRange {
                    min_firmware: Some("14.5".into()),
                    max_firmware: None,
                    key: "FAKE-REAL-B".into(),
                },
            ],
        };
        let decoy = real.decoy(b"secret", "user-1");
        assert_eq!(decoy, real.decoy(b"secret", "user-1"));
        assert_ne!(decoy, real.decoy(b"secret", "user-2"));
        assert_ne!(decoy, real.decoy(b"other", "user-1"));
        assert_eq!(decoy.version, 5);
        for (decoy, real) in decoy.keys.iter().zip(&real.keys) {
            assert_eq!(decoy.min_firmware, real.min_firmware);
            assert_eq!(decoy.max_firmware, real.max_firmware);
            assert_ne!(decoy.key, real.key);
            let groups: Vec<_> = decoy.key.split('-').map(str::len).collect();
            assert_eq!(groups, [8, 4, 4, 4, 12]);
            assert!(
                decoy
                    .key
                    .chars()
                    .all(|c| c == '-' || c.is_ascii_digit() || c.is_ascii_uppercase())
            );
        }
        assert_ne!(decoy.keys[0].key, decoy.keys[1].key);
    }

    #[test]
    fn debug_output_redacts_keys() {
        let map = EcpAuthKeyMap {
            version: 1,
            keys: vec![EcpAuthKeyRange {
                min_firmware: Some("14.5".into()),
                max_firmware: None,
                key: "FAKE-SECRET".into(),
            }],
        };
        let debug = format!("{map:?}");
        assert!(!debug.contains("FAKE-SECRET"));
        assert!(debug.contains("14.5"));
    }
}
