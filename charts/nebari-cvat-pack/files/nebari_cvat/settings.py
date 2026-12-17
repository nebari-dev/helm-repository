# Nebari overlay on CVAT Community's production settings (CVAT is MIT
# licensed; this file adds configuration and imports CVAT's code unchanged).
#
# What it adds: CVAT accepts the Keycloak access token that the Envoy Gateway
# forwards (SecurityPolicy oidc.forwardAccessToken) as proof of who the user
# is, logs that user in to a normal CVAT session, and provisions them into one
# shared organization. It is a gateway login, not a CVAT feature: CVAT never
# talks OIDC itself, and nothing from CVAT Enterprise is used or enabled.
#
# Selected with DJANGO_SETTINGS_MODULE=nebari_cvat.settings (the image default
# is cvat.settings.production, imported below, so every upstream setting and
# env var still applies).
import os

from cvat.settings.production import *  # noqa: F401,F403
from cvat.settings.production import AUTHENTICATION_BACKENDS, LOGGING, MIDDLEWARE

# Right after Django's AuthenticationMiddleware: it needs request.session and
# request.user, and everything after it (CVAT's IAM context, DRF) must see the
# user it logs in.
_AUTH_MIDDLEWARE = "django.contrib.auth.middleware.AuthenticationMiddleware"
MIDDLEWARE = list(MIDDLEWARE)
MIDDLEWARE.insert(
    MIDDLEWARE.index(_AUTH_MIDDLEWARE) + 1,
    "nebari_cvat.gateway_auth.GatewayTokenMiddleware",
)

# Needed so Django can reload the user from the session on later requests
# (get_user); the middleware calls the backend directly to log users in.
AUTHENTICATION_BACKENDS = [
    *AUTHENTICATION_BACKENDS,
    "nebari_cvat.gateway_auth.GatewayTokenBackend",
]

# CVAT's URLs, plus the API password page (views.py) when it is on.
ROOT_URLCONF = "nebari_cvat.urls"

# This module's log lines at INFO, to the pod log: who signed in, whether as
# admin, and what was refused. CVAT's root logger passes only warnings, which
# would drop the sign-in lines.
LOGGING = {
    **LOGGING,
    "loggers": {**LOGGING.get("loggers", {}), "nebari_cvat": {"level": "INFO"}},
}

# The token's `iss`. Keycloak with a fixed hostname puts its public URL here
# whichever endpoint minted the token.
NEBARI_OIDC_ISSUER = os.environ["NEBARI_OIDC_ISSUER"]
# In-cluster JWKS endpoint, so key fetches do not leave the cluster.
NEBARI_OIDC_JWKS_URL = os.environ["NEBARI_OIDC_JWKS_URL"]
# The Keycloak client the gateway logs in with. Checked against the token's
# `azp`, so a token minted for another client (JupyterHub, ArgoCD, ...) is
# not accepted here.
NEBARI_OIDC_CLIENT_ID = os.environ["NEBARI_OIDC_CLIENT_ID"]

# Keycloak groups admitted to this instance (full paths, as in the token's
# `groups` claim). Empty: any realm user. The gateway's SecurityPolicy checks
# the same list (both come from global.login.groups); checking it here as well
# means the instance does not depend on the gateway's configuration for who
# gets in.
NEBARI_CVAT_ALLOWED_GROUPS = [
    g.strip() for g in os.environ.get("NEBARI_CVAT_ALLOWED_GROUPS", "").split(",") if g.strip()
]

# Shared organization every gateway user is added to on first login, and the
# role they get. The role is only set when the membership is created, so a
# CVAT admin can change it afterwards and it sticks. Empty slug: no org.
NEBARI_CVAT_ORG_SLUG = os.environ.get("NEBARI_CVAT_ORG_SLUG", "")
NEBARI_CVAT_ORG_NAME = os.environ.get("NEBARI_CVAT_ORG_NAME", NEBARI_CVAT_ORG_SLUG)
NEBARI_CVAT_ORG_ROLE = os.environ.get("NEBARI_CVAT_ORG_ROLE", "maintainer")

# Keycloak groups (as they appear in the token's `groups` claim, so full paths
# like /cvat-admins when the mapper uses full.path) whose members are CVAT
# admins. Re-evaluated on every login and whenever the token's result changes,
# both ways: Keycloak is the source of truth for admin rights of gateway users.
NEBARI_CVAT_ADMIN_GROUPS = [
    g.strip() for g in os.environ.get("NEBARI_CVAT_ADMIN_GROUPS", "").split(",") if g.strip()
]

# The API password page (views.py): served only when this is "true"
# (global.login.apiPassword.enabled). A password it made keeps working after
# its user leaves the admitted groups, so it is off unless asked for.
NEBARI_CVAT_API_PASSWORD = os.environ.get("NEBARI_CVAT_API_PASSWORD", "").strip().lower() == "true"
