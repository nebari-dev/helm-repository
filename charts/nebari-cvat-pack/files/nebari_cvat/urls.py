# CVAT's URL conf (cvat.urls) unchanged, plus the API password page when
# NEBARI_CVAT_API_PASSWORD is set (global.login.apiPassword.enabled). Off, the
# path is not routed at all and CVAT answers it 404. Selected by ROOT_URLCONF
# in settings.py.
from cvat.urls import urlpatterns as _cvat_urlpatterns
from django.conf import settings
from django.urls import path

from . import views

urlpatterns = list(_cvat_urlpatterns)
if getattr(settings, "NEBARI_CVAT_API_PASSWORD", False):
    urlpatterns.insert(
        0, path("api/nebari/api-password", views.api_password, name="nebari-api-password")
    )
