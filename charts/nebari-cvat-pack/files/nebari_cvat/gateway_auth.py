# Gateway login for CVAT Community, as a Django middleware and auth backend.
# A configuration overlay on CVAT Community (MIT); it imports CVAT's own
# models unchanged and uses no CVAT Enterprise code or features.
#
# The Envoy Gateway runs the Keycloak login (SecurityPolicy oidc) and, with
# forwardAccessToken, sends the user's Keycloak access token upstream as
# `Authorization: Bearer <JWT>`. This middleware verifies that token's
# signature against Keycloak's JWKS, then logs the named user in to an ordinary
# CVAT (Django) session, creating and provisioning the account on first sight.
#
# The token is verified here rather than trusting a plain identity header,
# because the trust must not depend on the network path: a header such as
# X-Remote-User can be sent by any pod that reaches the CVAT Service, and
# NetworkPolicy is a second layer, not the one this relies on. A forged or
# altered token fails the signature check wherever it comes from.
#
# Requests without a JWT-shaped bearer token are left to CVAT's own
# authentication (`Token <key>` and `Bearer <key>` API tokens, basic auth, a
# session from /api/auth/login), for in-cluster API clients. One exception: a
# session that this login started is accepted only together with a gateway
# token, so its cookie is useless off the gateway path and the session
# lives no longer than the Keycloak login behind it.
import logging

import jwt
from django.conf import settings
from django.contrib.auth import get_user_model, login, logout
from django.contrib.auth.backends import ModelBackend
from django.contrib.auth.models import Group
from django.db import transaction
from django.http import JsonResponse
from django.utils import timezone

logger = logging.getLogger("nebari_cvat")

BACKEND_PATH = "nebari_cvat.gateway_auth.GatewayTokenBackend"
# Session keys. The first marks a session as started by this login (and holds
# the Keycloak session id it was started for); the second holds the admin
# result of the last sync.
_SESSION_KEY = "nebari_gateway_sid"
_SESSION_ADMIN_KEY = "nebari_gateway_admin"
# Set on a request that carried a verified gateway token, for views that must
# answer only the browser through the gateway (views.py).
REQUEST_CLAIMS_ATTR = "nebari_gateway_claims"
_jwks_client = None


def _jwks():
    global _jwks_client
    if _jwks_client is None:
        # The key set is cached for 5 minutes. No per-key cache (cache_keys):
        # that one never expires, so a key removed from the realm would stay
        # trusted until the pod restarts. A token with an unknown key id
        # refetches the set at most once per PyJWKClient cooldown (30 s), so
        # forged tokens cannot make this pod hammer Keycloak.
        _jwks_client = jwt.PyJWKClient(
            settings.NEBARI_OIDC_JWKS_URL, cache_keys=False, lifespan=300, timeout=5
        )
    return _jwks_client


def _groups(claims):
    groups = claims.get("groups")
    if not isinstance(groups, (list, tuple)):
        return set()
    return {g for g in groups if isinstance(g, str)}


def is_admin(claims):
    return bool(_groups(claims) & set(settings.NEBARI_CVAT_ADMIN_GROUPS))


def _gateway_token(request):
    """The bearer token if it is a JWT, else None.

    CVAT's own personal access tokens are also sent as `Bearer <key>`, but are
    `prefix.secret` (one dot); a JWT always has exactly two.
    """
    scheme, _, token = request.META.get("HTTP_AUTHORIZATION", "").partition(" ")
    token = token.strip()
    if scheme.lower() == "bearer" and token.count(".") == 2:
        return token
    return None


def verify(token):
    key = _jwks().get_signing_key_from_jwt(token).key
    claims = jwt.decode(
        token,
        key,
        algorithms=["RS256", "RS384", "RS512", "ES256", "ES384", "PS256"],
        issuer=settings.NEBARI_OIDC_ISSUER,
        # Keycloak access tokens carry aud "account" (or none); the client the
        # token was issued to is `azp`, checked below instead.
        options={"require": ["exp", "iat", "iss", "sub"], "verify_aud": False},
        leeway=30,
    )
    if claims.get("azp") != settings.NEBARI_OIDC_CLIENT_ID:
        raise jwt.InvalidTokenError("token was not issued to the CVAT client")
    # Access tokens only; an ID or refresh token is not a bearer credential.
    # Keycloak always sets typ, so a token without one is not accepted either.
    if claims.get("typ") != "Bearer":
        raise jwt.InvalidTokenError("not an access token")
    if not claims.get("preferred_username"):
        raise jwt.InvalidTokenError("no preferred_username claim")
    return claims


class GatewayTokenBackend(ModelBackend):
    """Creates and updates CVAT users from verified gateway token claims.

    Only answers to gateway_claims, so it never accepts a password and the
    existing CVAT login form is unaffected.
    """

    def authenticate(self, request, gateway_claims=None, **kwargs):
        if gateway_claims is None:
            return None
        user = self.sync_user(gateway_claims)
        return user if self.user_can_authenticate(user) else None

    @transaction.atomic
    def sync_user(self, claims):
        User = get_user_model()
        username = claims["preferred_username"]
        # A new user gets CVAT's default global role ("user") from CVAT's own
        # post_save signal (cvat/apps/iam/signals.py), as for a self-registered
        # account.
        user, created = User.objects.get_or_create(username=username)

        admin = is_admin(claims)
        user.email = claims.get("email", user.email) or ""
        user.first_name = (claims.get("given_name") or user.first_name)[:150]
        user.last_name = (claims.get("family_name") or user.last_name)[:150]
        user.is_staff = user.is_superuser = admin
        if created:
            # No CVAT password: the account is only reachable through the gateway.
            user.set_unusable_password()
        user.save()

        # CVAT's global role is Django group membership (settings.IAM_ROLES).
        admin_group = Group.objects.get(name=settings.IAM_ADMIN_ROLE)
        default_group = Group.objects.get(name=settings.IAM_DEFAULT_ROLE)
        if admin:
            user.groups.add(admin_group)
        else:
            user.groups.remove(admin_group)
            user.groups.add(default_group)

        if settings.NEBARI_CVAT_ORG_SLUG:
            self._ensure_membership(user)

        logger.info(
            "gateway login: %s (created=%s, admin=%s)", username, created, admin
        )
        return user

    def _ensure_membership(self, user):
        from cvat.apps.organizations.models import Membership, Organization

        org, _ = Organization.objects.get_or_create(
            slug=settings.NEBARI_CVAT_ORG_SLUG,
            defaults={"name": settings.NEBARI_CVAT_ORG_NAME},
        )
        # Role only on creation: later changes by a CVAT admin stick.
        Membership.objects.get_or_create(
            user=user,
            organization=org,
            defaults={
                "role": settings.NEBARI_CVAT_ORG_ROLE,
                "is_active": True,
                "joined_date": timezone.now(),
            },
        )


class GatewayTokenMiddleware:
    def __init__(self, get_response):
        self.get_response = get_response
        self.backend = GatewayTokenBackend()

    def __call__(self, request):
        # Accounts come from Keycloak. CVAT Community has no switch for
        # self-registration, and a self-registered local account would be a
        # second identity that outlives removal from Keycloak.
        if request.path.rstrip("/") == "/api/auth/register":
            return JsonResponse(
                {"detail": "Accounts are created from the platform login."}, status=403
            )

        token = _gateway_token(request)
        if token is None:
            # A session this login started, arriving without a gateway token:
            # not from the gateway (which forwards one on every request), so
            # it is ended instead of trusted. Sessions from /api/auth/login
            # (API clients) carry no marker and are left to CVAT.
            if _SESSION_KEY in request.session:
                logout(request)
            return self.get_response(request)

        try:
            claims = verify(token)
        except jwt.PyJWKClientConnectionError as e:
            # Keycloak unreachable (down, or a NetworkPolicy in the way): an
            # outage, not a bad token.
            logger.error("cannot fetch the realm's key set: %s", e)
            return JsonResponse(
                {"detail": "The platform login is unavailable. Try again shortly."},
                status=503,
            )
        except (jwt.PyJWTError, jwt.PyJWKClientError) as e:
            logger.warning("rejected gateway token: %s", e)
            return JsonResponse({"detail": "Invalid gateway token."}, status=401)

        # The instance's group gate, when it has one. The gateway's
        # SecurityPolicy checks the same groups first; this is the check the
        # instance itself owns, so admission does not rest on the gateway's
        # configuration alone. No account is created for a refused user, and
        # a session they still hold is ended.
        allowed = settings.NEBARI_CVAT_ALLOWED_GROUPS
        if allowed and not (_groups(claims) & set(allowed)):
            logger.warning(
                "refused %s: not in a group this instance admits",
                claims["preferred_username"],
            )
            if request.user.is_authenticated:
                logout(request)
            return JsonResponse(
                {"detail": "Your account is not in a group this server admits."},
                status=403,
            )

        # Sync the account on a new Keycloak session (sid), a different user,
        # or a change in the token's admin groups, not on every request. The
        # gateway refreshes the token every few minutes with the user's
        # current groups, so losing an admin group takes effect at the next
        # refresh, not at the next Keycloak login.
        sid = claims.get("sid") or claims.get("session_state") or ""
        admin = is_admin(claims)
        current = request.user
        if not (
            current.is_authenticated
            and current.get_username() == claims["preferred_username"]
            and request.session.get(_SESSION_KEY) == sid
            and request.session.get(_SESSION_ADMIN_KEY) == admin
        ):
            user = self.backend.authenticate(request, gateway_claims=claims)
            if user is None:
                logger.warning(
                    "refused %s: the CVAT account is inactive",
                    claims["preferred_username"],
                )
                if current.is_authenticated:
                    logout(request)
                return JsonResponse({"detail": "User is inactive."}, status=403)
            login(request, user, backend=BACKEND_PATH)
            request.session[_SESSION_KEY] = sid
            request.session[_SESSION_ADMIN_KEY] = admin
        setattr(request, REQUEST_CLAIMS_ATTR, claims)

        # Consumed. Removing it stops CVAT's AccessTokenAuthentication, which
        # also reads `Bearer`, from rejecting the JWT as an unknown CVAT token;
        # DRF then authenticates the request from the session set above.
        del request.META["HTTP_AUTHORIZATION"]
        return self.get_response(request)
