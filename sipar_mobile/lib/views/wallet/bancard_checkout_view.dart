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

  void _initWebView(bool isDark) {
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(isDark ? const Color(0xFF0F172A) : Colors.white)
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageFinished: (_) {
            if (mounted) setState(() => _isLoading = false);
          },
          onNavigationRequest: (request) {
            final uri = Uri.tryParse(request.url);
            final url = request.url.toLowerCase();

            if (url.contains('/bancard/return')) {
              final status = uri?.queryParameters['status']?.trim();
              final isFail = status == 'add_new_card_fail';
              if (mounted) Navigator.pop(context, !isFail);
              return NavigationDecision.prevent;
            }
            if (url.contains('/bancard/cancel')) {
              if (mounted) Navigator.pop(context, false);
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

    // Requisito móvil v1.25.1: pasar baseUrl seguro explícitamente
    _controller.loadHtmlString(
      _buildCheckoutHtml(isDark),
      baseUrl: widget.baseUrl,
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

    return '''
<!DOCTYPE html>
<html lang="es">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no">
  <script src="${widget.baseUrl}/checkout/javascript/dist/bancard-checkout-4.0.0.js"></script>
  <style>
    * { box-sizing: border-box; }
    body {
      margin: 0;
      padding: 16px;
      background-color: $bg;
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
    }
    #iframe-container {
      width: 100%;
      min-width: 320px;
      min-height: 520px;
    }
  </style>
</head>
<body>
  <div id="iframe-container"></div>
  <script type="application/javascript">
    window.onload = function () {
      var styles = {
        "form-background-color": "$bg",
        "button-background-color": "#10B981",
        "button-text-color": "#FFFFFF",
        "button-border-color": "#059669",
        "input-background-color": "$inputBg",
        "input-text-color": "$textCol",
        "input-placeholder-color": "#94A3B8",
        "input-border-color": "$borderCol"
      };
      $jsMethod('iframe-container', '${widget.processId}', styles);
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
