import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';

import '../../core/theme.dart';
import '../../models/bancard_models.dart';

class BancardCheckoutView extends StatefulWidget {
  final BancardFlowType flowType;
  final String processId;
  final String baseUrl;
  final String title;

  const BancardCheckoutView({
    super.key,
    required this.flowType,
    required this.processId,
    required this.baseUrl,
    required this.title,
  });

  @override
  State<BancardCheckoutView> createState() => _BancardCheckoutViewState();
}

class _BancardCheckoutViewState extends State<BancardCheckoutView> {
  late final WebViewController _controller;
  bool _isLoading = true;
  bool _initialized = false;
  bool _handledRedirect = false;

  String get _cleanBaseUrl =>
      widget.baseUrl.trim().replaceAll(RegExp(r'/+$'), '');

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_initialized) {
      _initialized = true;
      final isDark =
          MediaQuery.platformBrightnessOf(context) == Brightness.dark;
      _initWebView(isDark);
    }
  }

  bool _handleRedirectUrl(String rawUrl) {
    final uri = Uri.tryParse(rawUrl);
    final url = rawUrl.toLowerCase();

    if (url.contains('/bancard/return')) {
      if (_handledRedirect) return true;
      _handledRedirect = true;

      final status = uri?.queryParameters['status']?.trim().toLowerCase();
      final description = uri?.queryParameters['description']?.trim();

      final bool ok = switch (widget.flowType) {
        BancardFlowType.newCard => status == 'add_new_card_success',
        BancardFlowType.singleBuy || BancardFlowType.charge3ds =>
          status != 'payment_fail' && status != 'error',
      };

      debugPrint(
        '[BANCARD RESULT] flow=${widget.flowType} status=$status description=$description ok=$ok',
      );

      if (mounted) {
        Navigator.pop(context, {
          'ok': ok,
          'status': status,
          'description': description,
        });
      }
      return true;
    }

    if (url.contains('/bancard/cancel')) {
      if (_handledRedirect) return true;
      _handledRedirect = true;

      debugPrint('[BANCARD CANCEL] flow=${widget.flowType}');

      if (mounted) {
        Navigator.pop(context, {
          'ok': false,
          'status': 'cancelled',
          'description': 'Operación cancelada por el usuario.',
        });
      }
      return true;
    }

    return false;
  }

  void _initWebView(bool isDark) {
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(isDark ? const Color(0xFF0F172A) : Colors.white)
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageStarted: (url) {
            debugPrint('[BANCARD PAGE START] $url');
            _handleRedirectUrl(url);
          },
          onPageFinished: (url) {
            debugPrint('[BANCARD PAGE DONE] $url');
            if (mounted) setState(() => _isLoading = false);
          },
          onWebResourceError: (error) {
            debugPrint(
              '[BANCARD WEB ERROR] code=${error.errorCode} mainFrame=${error.isForMainFrame} desc=${error.description}',
            );
            if (error.isForMainFrame == true && mounted) {
              setState(() => _isLoading = false);
            }
          },
          onNavigationRequest: (request) {
            debugPrint('[BANCARD NAV] ${request.url}');
            if (_handleRedirectUrl(request.url)) {
              return NavigationDecision.prevent;
            }
            return NavigationDecision.navigate;
          },
        ),
      );

    // Requisito obligatorio de Bancard en Android: aceptar cookies de terceros
    if (_controller.platform is AndroidWebViewController) {
      final androidController =
          _controller.platform as AndroidWebViewController;
      final cookieManager =
          WebViewCookieManager().platform as AndroidWebViewCookieManager;
      cookieManager.setAcceptThirdPartyCookies(androidController, true);
    }

    // Requisito móvil v1.25.1: pasar baseUrl seguro explícitamente (sin barra final)
    _controller.loadHtmlString(
      _buildCheckoutHtml(isDark),
      baseUrl: _cleanBaseUrl,
    );
  }

  String _buildCheckoutHtml(bool isDark) {
    final jsMethod = switch (widget.flowType) {
      BancardFlowType.singleBuy => 'Bancard.Checkout.createForm',
      BancardFlowType.newCard => 'Bancard.Cards.createForm',
      BancardFlowType.charge3ds => 'Bancard.Charge3DS.createForm',
    };

    final bg = isDark ? '#0F172A' : '#FFFFFF';
    final inputBg = isDark ? '#1E293B' : '#F8FAFC';
    final textCol = isDark ? '#F8FAFC' : '#0F172A';
    final borderCol = isDark ? '#334155' : '#CBD5E1';
    final formBorderCol = isDark ? '#1E293B' : '#E2E8F0';
    final labelCol = isDark ? '#E2E8F0' : '#0F172A';
    final kycCol = isDark ? '#CBD5E1' : '#334155';
    final headerBg = isDark ? '#161E2E' : '#0F172A';
    final mutedCol = isDark ? '#94A3B8' : '#64748B';
    final tabBg = isDark ? '#1E293B' : '#F1F5F9';
    final encodedProcessId = jsonEncode(widget.processId);

    return '''
<!DOCTYPE html>
<html lang="es">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no">
  <script src="$_cleanBaseUrl/checkout/javascript/dist/bancard-checkout-4.0.0.js"></script>
  <style>
    * { box-sizing: border-box; }
    body {
      margin: 0;
      padding: 16px;
      background-color: $bg;
      color: $textCol;
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
    }
    #iframe-container {
      width: 100%;
      min-width: 320px;
      min-height: 520px;
    }
    .bancard-error {
      padding: 16px;
      border-radius: 12px;
      border: 1px solid #EF4444;
      color: #EF4444;
      font-size: 14px;
    }
  </style>
</head>
<body>
  <div id="iframe-container"></div>
  <script type="application/javascript">
    window.onload = function () {
      var container = document.getElementById('iframe-container');
      if (typeof Bancard === 'undefined') {
        container.innerHTML = '<div class="bancard-error">No se pudo cargar el formulario seguro de Bancard. Verifica tu conexión.</div>';
        return;
      }

      var styles = {
        "form-background-color": "$bg",
        "form-border-color": "$formBorderCol",
        "header-background-color": "$headerBg",
        "header-text-color": "#FFFFFF",
        "hr-border-color": "$formBorderCol",
        "button-background-color": "#10B981",
        "button-text-color": "#FFFFFF",
        "button-border-color": "#059669",
        "input-background-color": "$inputBg",
        "input-text-color": "$textCol",
        "input-placeholder-color": "#94A3B8",
        "input-border-color": "$borderCol",
        "input-error-color": "#EF4444",
        "input-cvv-color": "$mutedCol",
        "label-text-color": "$labelCol",
        "label-kyc-text-color": "$kycCol",
        "tab-main-color": "#0EA5E9",
        "tab-background-color": "$tabBg",
        "floating-placeholder": "true"
      };

      try {
        $jsMethod('iframe-container', $encodedProcessId, styles);
      } catch (e) {
        container.innerHTML = '<div class="bancard-error">Error al inicializar Bancard: ' + e.message + '</div>';
      }
    };
  </script>
</body>
</html>
''';
  }

  @override
  Widget build(BuildContext context) {
    final isDark = MediaQuery.platformBrightnessOf(context) == Brightness.dark;
    return Scaffold(
      backgroundColor: isDark ? const Color(0xFF0F172A) : Colors.white,
      appBar: AppBar(
        title: Text(
          widget.title,
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
        ),
        backgroundColor: isDark ? const Color(0xFF161E2E) : Colors.white,
        foregroundColor: isDark ? Colors.white : SiparColors.dark,
        elevation: 0,
      ),
      body: Stack(
        children: [
          WebViewWidget(controller: _controller),
          if (_isLoading)
            const Center(
              child: CircularProgressIndicator(color: SiparColors.green),
            ),
        ],
      ),
    );
  }
}
