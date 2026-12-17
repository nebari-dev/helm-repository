# The API password page: gives a signed-in user a password for their CVAT
# account, for API clients that can only log in with a username and password
# (FiftyOne's CVAT backend posts to /api/auth/login and has no token option).
# Served only when NEBARI_CVAT_API_PASSWORD is on (urls.py).
#
# Accounts created by the gateway login have no usable password, and CVAT's
# own password change needs the old one, so without this page those clients
# cannot sign in at all. The gateway runs the Keycloak login on every public
# path, /api/auth/login included, so the password is only usable from inside
# the cluster, by the peers the backend's NetworkPolicy admits.
#
# The password is generated here, never chosen: 256 random bits, shown once.
# Those peers can try passwords against /api/auth/login and basic auth with no
# effective rate limit (CVAT's anonymous limit goes by a client address the
# caller can set, and basic auth has none), so a chosen password would be open
# to guessing and a reused one would put a platform password into CVAT's
# database and into notebooks.
#
# Answers only a request that carried a verified gateway token (so only the
# browser, through the gateway and its Keycloak login); a session, CVAT token
# or the password itself is not enough to change it here. Django's CSRF
# middleware checks the form post.
import html
import secrets

from django.contrib.auth import update_session_auth_hash
from django.http import HttpResponse
from django.middleware.csrf import get_token
from django.views.decorators.cache import never_cache
from django.views.decorators.http import require_http_methods

from .gateway_auth import REQUEST_CLAIMS_ATTR, logger

_PAGE = """<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>API password</title>
<style>
body {{ font-family: system-ui, sans-serif; max-width: 38rem; margin: 3rem auto; padding: 0 1rem; color: #1f2933; }}
button {{ margin-top: .5rem; padding: .5rem 1rem; }}
form {{ display: inline-block; margin-right: .5rem; }}
.note {{ background: #f1f5f9; border: 1px solid #cbd5e1; border-radius: 6px; padding: .75rem 1rem; }}
.error {{ background: #fef2f2; border: 1px solid #fecaca; border-radius: 6px; padding: .75rem 1rem; }}
code {{ background: #f1f5f9; padding: 0 .25rem; overflow-wrap: anywhere; }}
</style></head><body>
<h1>API password</h1>
{body}
<p><a href="/">Back to annotation</a></p>
</body></html>"""


def _render(body, status=200):
    return HttpResponse(_PAGE.format(body=body), status=status)


def _button(request, action, label):
    return f"""<form method="post">
<input type="hidden" name="csrfmiddlewaretoken" value="{html.escape(get_token(request))}">
<input type="hidden" name="action" value="{action}">
<button type="submit">{label}</button>
</form>"""


def _form(request, error=""):
    user = request.user
    has_password = user.has_usable_password()
    state = (
        "Your account has an API password. A new one replaces it."
        if has_password
        else "Your account has no API password yet."
    )
    return (
        (f'<div class="error"><p>{html.escape(error)}</p></div>' if error else "")
        + f"""<p>A password for scripts that sign in to this annotation server
with a username and password, such as a CVAT client library in a notebook. You sign in here through the platform login; the password is only
for those scripts and works only from inside the cluster.</p>
<p class="note">Username: <code>{html.escape(user.get_username())}</code><br>{state}</p>
<p>The password is generated for you and shown once. Making a new one, or
removing it, signs out every script that uses the old one.</p>
"""
        + _button(request, "generate", "Generate a new API password")
        + (_button(request, "remove", "Remove the API password") if has_password else "")
    )


def _revoke_api_sessions(request, user):
    # Every /api/auth/login hands out a REST token (`Authorization: Token
    # <key>`) that never expires and survives a password change, so it goes
    # with the old password. Sessions from the old password end because their
    # hash no longer matches; this browser's session is kept.
    from rest_framework.authtoken.models import Token

    Token.objects.filter(user=user).delete()
    update_session_auth_hash(request, user)


@never_cache
@require_http_methods(["GET", "POST"])
def api_password(request):
    if getattr(request, REQUEST_CLAIMS_ATTR, None) is None or not request.user.is_authenticated:
        return _render(
            "<p>Open this page in your browser, through the platform login.</p>",
            status=403,
        )
    if request.method == "GET":
        return _render(_form(request))

    user = request.user
    action = request.POST.get("action", "")
    if action == "remove":
        user.set_unusable_password()
        user.save(update_fields=["password"])
        _revoke_api_sessions(request, user)
        logger.info("API password removed: %s", user.get_username())
        return _render(
            f"""<p class="note">API password removed for
<code>{html.escape(user.get_username())}</code>. Scripts that used it are signed out.</p>"""
        )
    if action != "generate":
        return _render(_form(request, "Unknown action."), status=400)

    # Anything else the client sent (a password of its own, say) is ignored.
    password = secrets.token_hex(32)
    user.set_password(password)
    user.save(update_fields=["password"])
    _revoke_api_sessions(request, user)
    logger.info("API password generated: %s", user.get_username())
    return _render(
        f"""<p class="note">Username: <code>{html.escape(user.get_username())}</code><br>
API password: <code id="api-password">{password}</code></p>
<p>Copy it now: it is not shown again. If you lose it, generate a new one here.
Keep it out of notebooks you share; read it with <code>getpass</code> or from
an environment variable set in your own session.</p>"""
    )
