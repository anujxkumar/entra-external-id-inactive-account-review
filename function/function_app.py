"""Signed-in front door for the External ID bulk-disable Logic App.

Easy Auth (Microsoft Entra ID, workforce tenant) signs the admin in before any code runs.
This function then:
  * requires the app role ExtID.Approver,
  * forwards only the known review parameters to the bulk-disable Logic App,
  * calls the Logic App with the Function App's managed identity (the Logic App accepts no other caller),
  * passes the signed-in admin as X-Approved-By (taken from Easy Auth, never from the browser),
  * blocks cross-site "disable" requests (CSRF).
"""
import azure.functions as func, base64, json, os, re, urllib.parse, urllib.request, urllib.error

app = func.FunctionApp(http_auth_level=func.AuthLevel.ANONYMOUS)
REQUIRED_ROLE = os.environ.get("APPROVER_ROLE", "ExtID.Approver")
LA_AUDIENCE = os.environ.get("LA_AUDIENCE", "https://management.azure.com/")
ALLOWED = {"mode": r"^(view|run)$", "ts": r"^\d{1,20}$", "only": r"^[0-9a-fA-F-]{36}$",
           "exclude": r"^[0-9a-fA-F,-]{0,20000}$"}


def _principal(req):
    raw = req.headers.get("x-ms-client-principal")
    if not raw:
        return None, []
    try:
        p = json.loads(base64.b64decode(raw))
    except Exception:
        return None, []
    claims = p.get("claims", [])
    rtype = p.get("role_typ", "roles")
    roles = [c["val"] for c in claims if c.get("typ") in (rtype, "roles")]
    name = req.headers.get("x-ms-client-principal-name") or next(
        (c["val"] for c in claims if c.get("typ") in ("preferred_username", "name")), None)
    return name, roles


def _html(status, title, msg):
    body = (f'<html><body style="font-family:Segoe UI,Arial;margin:30px"><h2>{title}</h2>'
            f'<p>{msg}</p></body></html>')
    return func.HttpResponse(body, status_code=status, mimetype="text/html", charset="utf-8")


def _deny(name):
    who = (name or "anonymous").replace("<", "&lt;")
    return _html(403, "Access denied", f"{who} does not have the {REQUIRED_ROLE} role for this page.")


def _mi_token(resource):
    url = f"{os.environ['IDENTITY_ENDPOINT']}?resource={urllib.parse.quote(resource)}&api-version=2019-08-01"
    r = urllib.request.Request(url, headers={"X-IDENTITY-HEADER": os.environ["IDENTITY_HEADER"]})
    return json.load(urllib.request.urlopen(r, timeout=15))["access_token"]


@app.route(route="whoami", methods=["GET"])
def whoami(req: func.HttpRequest) -> func.HttpResponse:
    name, roles = _principal(req)
    if REQUIRED_ROLE not in roles:
        return _deny(name)
    return func.HttpResponse(f"Signed in as: {name} | roles: {', '.join(roles)}", status_code=200)


@app.route(route="review", methods=["GET"])
def review(req: func.HttpRequest) -> func.HttpResponse:
    name, roles = _principal(req)
    if REQUIRED_ROLE not in roles:
        return _deny(name)

    tenant = (req.params.get("t") or "default").lower()
    if not re.match(r"^[a-z0-9]{1,20}$", tenant):
        return _html(400, "Bad request", "Unknown tenant.")
    target = os.environ.get(f"LA_BULK_URL_{tenant.upper()}")
    if not target:
        return _html(400, "Bad request", "Unknown tenant.")

    fwd = {}
    for k, rx in ALLOWED.items():
        v = req.params.get(k)
        if v is not None and v != "":
            if not re.match(rx, v):
                return _html(400, "Bad request", f"Invalid value for {k}.")
            fwd[k] = v

    if fwd.get("mode") == "run":
        # Only the review page itself may start a disable (blocks links/forms from other sites).
        site = req.headers.get("sec-fetch-site")
        ref = req.headers.get("referer", "")
        host = req.headers.get("x-forwarded-host") or req.headers.get("host", "")
        same = (site == "same-origin") if site else urllib.parse.urlparse(ref).netloc == host
        if not same:
            return _html(403, "Blocked", "Disabling must be confirmed from the review page. Open the link from the email again.")

    url = target + ((("&" if "?" in target else "?") + urllib.parse.urlencode(fwd)) if fwd else "")
    try:
        tok = _mi_token(LA_AUDIENCE)
        r = urllib.request.Request(url, headers={"Authorization": f"Bearer {tok}",
                                                 "X-Approved-By": name or "unknown"})
        resp = urllib.request.urlopen(r, timeout=230)
        status, body, ctype = resp.status, resp.read(), resp.headers.get("Content-Type", "text/html")
    except urllib.error.HTTPError as e:
        status, body, ctype = e.code, e.read(), e.headers.get("Content-Type", "text/plain")
    except Exception as e:
        return _html(502, "Service unavailable", f"The review service did not respond ({type(e).__name__}). Try again in a minute.")
    return func.HttpResponse(body, status_code=status, headers={"Content-Type": ctype,
                             "Cache-Control": "no-store", "X-Frame-Options": "DENY",
                             "Referrer-Policy": "same-origin"})
