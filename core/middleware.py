import re

from django.conf import settings
from django.contrib.auth import logout
from django.http import JsonResponse
from django.shortcuts import redirect


class ServerSessionMiddleware:
    """Требует повторный вход после каждого нового запуска Django."""

    def __init__(self, get_response):
        self.get_response = get_response

    def __call__(self, request):
        if request.path.startswith('/api/') and not request.user.is_authenticated:
            return JsonResponse(
                {'ok': False, 'error': 'Требуется авторизация'},
                status=401,
            )
        if request.user.is_authenticated:
            session_run_id = request.session.get('_server_run_id')
            if session_run_id != settings.SERVER_RUN_ID:
                logout(request)
                if request.path.startswith('/api/'):
                    return JsonResponse(
                        {'ok': False, 'error': 'Требуется повторная авторизация'},
                        status=401,
                    )
                return redirect('/login/?next=' + request.get_full_path())
        return self.get_response(request)


class StaffApiWriteMiddleware:
    """Полный доступ к редактированию — у суперпользователя.

    Обычному пользователю разрешены просмотр и работа с заказами/конфигуратором
    (создание и подтверждение вариантов, подбор и поиск изделий).
    Справочники, каталог, спецификации, маршруты и настройки шаблонов — только чтение.
    """

    ORDINARY_ALLOWED_WRITE_PATTERNS = (
        re.compile(r'^/api/orders(?:/|$)'),
        re.compile(r'^/api/configuration/check/$'),
        re.compile(r'^/api/configuration/variants/$'),
        re.compile(r'^/api/products/(?:filter/|for-category/\d+/filter/)'),
    )

    def __init__(self, get_response):
        self.get_response = get_response

    def _ordinary_can_write(self, path):
        return any(pattern.match(path) for pattern in self.ORDINARY_ALLOWED_WRITE_PATTERNS)

    def __call__(self, request):
        if (
            request.path.startswith('/api/')
            and request.method not in ('GET', 'HEAD', 'OPTIONS')
            and not request.user.is_superuser
            and not self._ordinary_can_write(request.path)
        ):
            return JsonResponse(
                {'ok': False, 'error': 'Доступно только для просмотра (требуются права суперпользователя)'},
                status=403,
            )
        return self.get_response(request)
