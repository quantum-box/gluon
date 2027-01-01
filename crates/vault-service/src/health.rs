//! What could be better about a password, without letting it out.

use crate::Code;
use vault_format::{ItemPayload, Site};
use vault_use::site;

/// Sites that take one-time codes like those that Gluon makes, by their registrable domain. Only large ones, and only
/// where this is known, so silence means nothing. Checked against 2fa.directory where it could be read, December 2026.
const ONE_TIME_CODES: &str = "
airtable.com amazon.co.jp amazon.com asana.com atlassian.com backblaze.com binance.com bitbucket.org bitflyer.com bitwarden.com
box.com chatwork.com cloudflare.com coinbase.com coincheck.com cybozu.com digitalocean.com discord.com docker.com dropbox.com
ea.com epicgames.com evernote.com facebook.com fastmail.com figma.com gandi.net github.com gitlab.com godaddy.com google.com
heroku.com hetzner.com hubspot.com instagram.com kraken.com linkedin.com live.com mailchimp.com mega.io microsoft.com miro.com
monday.com moneyforward.com mongodb.com myheritage.com namecheap.com netlify.com nintendo.com notion.so npmjs.com openai.com
ovh.com patreon.com paypal.com pcloud.com playstation.com porkbun.com proton.me pypi.org reddit.com roblox.com salesforce.com
sentry.io shopify.com slack.com snapchat.com squarespace.com stripe.com sync.com tiktok.com trello.com tresorit.com tumblr.com
twitch.tv twitter.com ubisoft.com wise.com wordpress.com x.com yahoo.com zoho.com zoom.us
";

/// A password alone opens it, although the site would take a one-time code too.
pub(crate) fn could_have_code(p: &ItemPayload) -> bool {
    p.totp.is_none() && p.passkeys.is_empty() && p.urls.iter().any(takes_codes)
}

fn takes_codes(s: &Site) -> bool {
    let page = site::parse_origin(&s.url, false);
    let domain = page.as_ref().and_then(|p| site::registrable_domain(p.host()));
    domain.is_some_and(|d| ONE_TIME_CODES.split_ascii_whitespace().any(|known| known == d))
}

/// The name of a password in the lists of Have I Been Pwned: SHA-1, in capital hex digits. No protection in itself,
/// so only the first [`PREFIX`] of them may leave.
fn listed_name(secret: &str) -> String {
    vault_crypto::sha1(secret.as_bytes()).iter().map(|b| format!("{b:02X}")).collect()
}
/// About a thousand other passwords of the lists begin the same.
pub(crate) const PREFIX: usize = 5;
/// The answers are about 40 KiB.
pub(crate) const ANSWER: usize = 1024 * 1024;

pub(crate) fn prefix(secret: &str) -> String {
    listed_name(secret)[..PREFIX].into()
}

/// How often it was seen, by the answer for its prefix: a line `<the other digits>:<times>` for each. Padding has 0 times.
pub(crate) fn times(secret: &str, answer: &str) -> Result<u64, Code> {
    let name = zeroize::Zeroizing::new(listed_name(secret));
    let mut found = 0;
    let mut lines = 0;
    for line in answer.lines().filter(|l| !l.is_empty()) {
        let (rest, n) = line.trim_end().split_once(':').ok_or(Code::BadRequest)?;
        if rest.len() != name.len() - PREFIX || !rest.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(Code::BadRequest);
        }
        let n: u64 = n.parse().map_err(|_| Code::BadRequest)?;
        if rest.eq_ignore_ascii_case(&name[PREFIX..]) {
            found = n;
        }
        lines += 1;
    }
    // An empty page says nothing, and must not look like good news.
    if lines == 0 { Err(Code::BadRequest) } else { Ok(found) }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_listed_password_is_found_by_the_rest_of_its_name() {
        // SHA-1 of "password", as printed everywhere.
        assert_eq!(listed_name("password"), "5BAA61E4C9B93F3F0682250B6CF8331B7EE68FD8");
        assert_eq!(prefix("password"), "5BAA6");
        let other = "0018A45C4D1DEF81644B54AB7F969B88D65:3";
        let answer = format!("{other}\r\n1E4C9B93F3F0682250B6CF8331B7EE68FD8:9545824\r\n");
        assert_eq!(times("password", &answer), Ok(9_545_824));
        assert_eq!(times("password", &answer.to_lowercase()), Ok(9_545_824));
        assert_eq!(times("password", other), Ok(0));
        assert_eq!(times("password", "1E4C9B93F3F0682250B6CF8331B7EE68FD8:0"), Ok(0), "padding");
        for bad in ["", "\r\n", "<html>", "1E4C9B93F3F0682250B6CF8331B7EE68FD8", "1E4C:5", "1E4C9B93F3F0682250B6CF8331B7EE68FD8:-1", &format!("{answer}:")] {
            assert_eq!(times("password", bad), Err(Code::BadRequest), "{bad}");
        }
    }

    #[test]
    fn only_known_sites_are_said_to_take_codes() {
        let of = |url: &str| takes_codes(&Site { url: url.into(), whole_site: false });
        for (url, known) in [("https://github.com/login", true), ("https://accounts.google.com", true), ("https://github.com.evil.test", false), ("http://github.com", false), ("https://example.com", false), ("github.com", false)] {
            assert_eq!(of(url), known, "{url}");
        }
        for d in ONE_TIME_CODES.split_ascii_whitespace() {
            assert_eq!(site::registrable_domain(d), Some(d));
            assert!(of(&format!("https://{d}")));
        }
        assert!(ONE_TIME_CODES.split_ascii_whitespace().is_sorted());
    }
}
