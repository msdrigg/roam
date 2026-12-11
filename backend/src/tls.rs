/// Selects aws-lc-rs as the process-wide rustls provider. Call before any TLS client is built.
pub fn install_crypto_provider() {
    // An earlier install (tests, a second call) leaves the existing provider in place.
    let _ = rustls::crypto::aws_lc_rs::default_provider().install_default();
}

#[cfg(test)]
mod tests {
    #[test]
    fn a_client_config_can_be_built_after_install() {
        super::install_crypto_provider();
        let roots = rustls::RootCertStore::empty();
        let _ = rustls::ClientConfig::builder()
            .with_root_certificates(roots)
            .with_no_client_auth();
    }
}
