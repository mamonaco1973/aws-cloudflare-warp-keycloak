"""Sign in to one of the lab's sites from the WARP device, like a browser.

validate.sh runs this inside the WARP client container (warp_client.sh),
a device outside the VPC: Keycloak's name resolves to the internal ALB's
10.x address, which the device reaches only through WARP and the
tunnel's private route. Standard library only.

    printf '%s\n%s\n' USER PASSWORD | python3 -I signin.py URL

URL is the site, e.g. https://aws-saml.example.com/. The AD user's name
and password come on stdin, so they never appear on a command line.

It follows every hop the way a browser would, cookies included:

    site                   302 to Access
    Access                 its login page, whose script follows the one
                           login's link to Keycloak (one login per app)
    Keycloak               login form: fill in the AD user, submit
    Keycloak               SAML: an auto-submitting form that POSTs the
                           signed assertion to Access's callback
                           OIDC: a 302 to Access's callback with a code
    Access callback        SAML: checks the signature, 302 back to the site
                           OIDC: must call Keycloak's token URL itself
    site                   the page, and /cdn-cgi/access/get-identity

Prints one JSON object:

    result          "page"            signed in, the site's page came back
                    "denied"          Access refused the account
                    "callback_error"  Access's callback failed
                    "keycloak_error"  Keycloak refused the login
                    "error"           anything else
    keycloak_login  whether Keycloak accepted the AD password
    hops            "STATUS host path" for every request, queries dropped
    assertion       SAML only: issuer, NameID, attributes and whether the
                    response and assertion carry signatures
    callback        the callback's status and page text, when it fails
    page            the site's "Signed in as" and "Access login" fields
    identity        what Access recorded (get-identity), trimmed
    detail          the text of the last page when nothing above applies
"""

import base64
import html
import http.cookiejar
import json
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
from html.parser import HTMLParser

DENIED_TEXT = "That account does not have access"

UA = ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36 Edg/131.0.0.0")


class NoRedirect(urllib.request.HTTPRedirectHandler):
    """Hand every 3xx back, so each hop is seen and recorded."""

    def redirect_request(self, *args, **kwargs):
        return None


class Page(HTMLParser):
    """Forms (action, inputs), the title and the visible text."""

    def __init__(self):
        super().__init__()
        self.forms = []
        self.title = ""
        self.text = []
        self.ids = {}
        self.idp_links = []
        self._in = None
        self._id = None
        self._skip = 0

    def handle_starttag(self, tag, attrs):
        a = dict(attrs)
        if tag == "form":
            self.forms.append({"action": a.get("action", ""),
                               "id": a.get("id", ""), "inputs": {}})
        elif tag == "input" and self.forms and a.get("name"):
            self.forms[-1]["inputs"][a["name"]] = a.get("value", "")
        elif tag == "a" and "js-idp" in (a.get("class") or "").split():
            self.idp_links.append(a.get("href", ""))
        elif tag == "title":
            self._in = "title"
        elif tag in ("script", "style"):
            self._skip += 1
        if a.get("id"):
            self._id = a["id"]

    def handle_endtag(self, tag):
        if tag == "title":
            self._in = None
        elif tag in ("script", "style") and self._skip:
            self._skip -= 1

    def handle_data(self, data):
        if self._in == "title":
            self.title += data
        elif not self._skip and data.strip():
            self.text.append(data.strip())
            if self._id:
                self.ids.setdefault(self._id, data.strip())
                self._id = None


def text_of(page, limit=700):
    s = re.sub(r"\s+", " ", " ".join(page.text)).strip()
    return s[:limit]


def credentials():
    """The AD user and password, one per line on stdin."""
    lines = sys.stdin.read().splitlines()
    return lines[0].split("\\")[-1], lines[1]


def assertion_summary(b64):
    """What Keycloak put in the SAML response, read without a library."""
    xml = base64.b64decode(b64).decode("utf-8", "replace")
    attrs = {}
    for name, body in re.findall(
            r'<(?:\w+:)?Attribute\b[^>]*\bName="([^"]+)"[^>]*>(.*?)'
            r'</(?:\w+:)?Attribute>', xml, re.S):
        attrs[name] = [html.unescape(v) for v in re.findall(
            r"<(?:\w+:)?AttributeValue[^>]*>([^<]*)<", body)]
    issuer = re.search(r"<(?:\w+:)?Issuer[^>]*>([^<]+)<", xml)
    nameid = re.search(r"<(?:\w+:)?NameID[^>]*>([^<]+)<", xml)
    dest = re.search(r'Destination="([^"]+)"', xml)
    return {
        "issuer": issuer.group(1) if issuer else None,
        "destination": dest.group(1) if dest else None,
        "name_id": nameid.group(1) if nameid else None,
        "attributes": attrs,
        "signatures": len(re.findall(r"<(?:\w+:)?Signature[ >]", xml)),
    }


def main():
    url = sys.argv[1]
    site_host = urllib.parse.urlsplit(url).hostname
    user, password = credentials()

    jar = http.cookiejar.CookieJar()
    opener = urllib.request.build_opener(
        urllib.request.HTTPCookieProcessor(jar), NoRedirect)

    out = {"url": url, "user": user, "result": "error",
           "keycloak_login": False, "hops": []}

    def go(target, form=None):
        data = urllib.parse.urlencode(form).encode() if form is not None else None
        req = urllib.request.Request(target, data=data, headers={
            "User-Agent": UA,
            "Accept": "text/html,application/xhtml+xml,*/*;q=0.8",
            "Accept-Language": "en-US,en;q=0.9",
        })
        try:
            r = opener.open(req, timeout=25)
            status, headers, body = r.status, r.headers, r.read()
        except urllib.error.HTTPError as e:
            status, headers, body = e.code, e.headers, e.read()
        except (urllib.error.URLError, OSError) as e:
            parts = urllib.parse.urlsplit(target)
            out["hops"].append(f"ERR {parts.hostname} {parts.path} {e}")
            raise
        parts = urllib.parse.urlsplit(target)
        method = "POST" if form is not None else "GET"
        out["hops"].append(f"{status} {method} {parts.hostname}{parts.path}")
        return status, headers, body.decode("utf-8", "replace")

    target, form = url, None
    submitted = False
    idp_followed = False
    for _ in range(25):
        status, headers, body = go(target, form)
        here = urllib.parse.urlsplit(target)
        form = None

        if 300 <= status < 400 and headers.get("Location"):
            target = urllib.parse.urljoin(target, headers["Location"])
            continue

        page = Page()
        page.feed(body)

        # Keycloak's login form.
        login = next((f for f in page.forms
                      if "password" in f["inputs"] and "username" in f["inputs"]),
                     None)
        if login:
            if submitted:
                out["result"] = "keycloak_error"
                out["detail"] = text_of(page)
                break
            submitted = True
            form = dict(login["inputs"], username=user, password=password)
            target = urllib.parse.urljoin(target, html.unescape(login["action"]))
            continue

        # SAML in either direction: Keycloak's response to Access, or an
        # AuthnRequest Access sends with the POST binding.
        saml = next((f for f in page.forms
                     if "SAMLResponse" in f["inputs"] or "SAMLRequest" in f["inputs"]),
                    None)
        if saml:
            if "SAMLResponse" in saml["inputs"]:
                out["keycloak_login"] = True
                out["assertion"] = assertion_summary(saml["inputs"]["SAMLResponse"])
            form = saml["inputs"]
            target = urllib.parse.urljoin(target, html.unescape(saml["action"]))
            continue

        # Access refused the account: it shows its login page again, with
        # this message instead of moving on to the identity provider.
        if DENIED_TEXT in body:
            out["result"] = "denied"
            out["detail"] = DENIED_TEXT
            break

        # Access's login page lists the app's logins as js-idp links, and
        # its script follows the link itself when there is only one. Once
        # only: a second time round means Access sent the browser back
        # without saying why, and following again would loop.
        if len(page.idp_links) == 1 and not idp_followed:
            idp_followed = True
            target = urllib.parse.urljoin(target, html.unescape(page.idp_links[0]))
            continue

        # A page that moves on by script or meta refresh.
        m = (re.search(r'http-equiv=["\']refresh["\'][^>]*url=([^"\'>]+)', body, re.I)
             or re.search(r'window\.location(?:\.href)?\s*=\s*["\']([^"\']+)', body))
        if m and status == 200 and here.hostname != site_host:
            target = urllib.parse.urljoin(target, html.unescape(m.group(1)))
            continue

        # Back at the site with its page: signed in.
        if here.hostname == site_host and status == 200 and "cf-wkc" in page.title:
            out["result"] = "page"
            out["page"] = {"title": page.title.strip(),
                           "login": page.ids.get("login"),
                           "user": page.ids.get("user")}
            s, _, b = go(urllib.parse.urljoin(url, "/cdn-cgi/access/get-identity"))
            if s == 200:
                ident = json.loads(b)
                out["identity"] = {
                    "email": ident.get("email"),
                    "idp": ident.get("idp"),
                    "groups": ident.get("groups"),
                }
            break

        # Stopped somewhere else: say where and what it said.
        if "/cdn-cgi/access/callback" in here.path:
            out["result"] = "callback_error"
            out["callback"] = {"status": status, "title": page.title.strip(),
                               "text": text_of(page)}
        elif here.hostname and here.hostname.endswith("cloudflareaccess.com") \
                or (here.hostname == site_host and status == 403):
            out["result"] = "denied"
            out["detail"] = text_of(page)
        elif submitted:
            out["result"] = "keycloak_error"
            out["detail"] = text_of(page)
        else:
            out["detail"] = text_of(page)
        break

    # A code reaching the callback means Keycloak accepted the login.
    if any("/cdn-cgi/access/callback" in h for h in out["hops"]):
        out["keycloak_login"] = True
    print(json.dumps(out))


if __name__ == "__main__":
    main()
