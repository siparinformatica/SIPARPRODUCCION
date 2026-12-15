import 'package:flutter/foundation.dart';
import 'package:dio/dio.dart';
import '../core/api_client.dart';
import '../models/bancard_models.dart';

class BancardService {
  static String _extractError(DioException e, String fallback) {
    final detail = e.response?.data?['detail'];
    if (detail is String && detail.isNotEmpty) return detail;
    if (detail is List && detail.isNotEmpty) {
      final first = detail.first;
      if (first is Map && first['dsc'] != null) return first['dsc'].toString();
    }
    return fallback;
  }

  /// Lista las tarjetas catastradas del usuario (máximo 5 según Bancard).
  static Future<List<BancardCard>> getUserCards() async {
    try {
      final res = await ApiClient.dio.get('/api/v1/bancard/cards');
      debugPrint('[BANCARD CARDS OK] ${res.data}');
      final list = res.data['cards'] as List<dynamic>? ?? [];
      return list
          .map((e) => BancardCard.fromJson(Map<String, dynamic>.from(e as Map)))
          .toList();
    } on DioException catch (e) {
      debugPrint(
        '[BANCARD CARDS ERROR] ${e.response?.statusCode} -> ${e.response?.data}',
      );
      return [];
    } catch (e) {
      debugPrint('[BANCARD CARDS PARSE] $e');
      return [];
    }
  }

  /// Inicia el catastro de una nueva tarjeta y retorna el process_id para el iframe.
  static Future<BancardCheckoutSession> requestNewCard({
    String cellPhone = '0981000000',
  }) async {
    try {
      final res = await ApiClient.dio.post(
        '/api/v1/bancard/cards/new',
        data: {'user_cell_phone': cellPhone},
      );
      return BancardCheckoutSession(
        processId: res.data['process_id'].toString(),
        baseUrl: res.data['bancard_base_url'].toString(),
      );
    } on DioException catch (e) {
      throw Exception(
        _extractError(e, 'No se pudo iniciar el registro de tarjeta.'),
      );
    }
  }

  /// Elimina una tarjeta guardada usando su alias_token.
  static Future<void> deleteCard(String aliasToken) async {
    try {
      await ApiClient.dio.delete(
        '/api/v1/bancard/cards',
        data: {'alias_token': aliasToken},
      );
    } on DioException catch (e) {
      throw Exception(_extractError(e, 'No se pudo eliminar la tarjeta.'));
    }
  }

  /// Inicia un Pago Ocasional (habilita Tarjeta, QR Bancard y PIX en el iframe).
  static Future<BancardCheckoutSession> createSingleBuy({
    required double amountPyg,
    String description = 'Recarga Wallet SIPAR',
  }) async {
    try {
      final res = await ApiClient.dio.post(
        '/api/v1/bancard/single-buy',
        data: {'amount_pyg': amountPyg, 'description': description},
      );
      return BancardCheckoutSession(
        processId: res.data['process_id'].toString(),
        baseUrl: res.data['bancard_base_url'].toString(),
        shopProcessId: (res.data['shop_process_id'] as num).toInt(),
      );
    } on DioException catch (e) {
      throw Exception(
        _extractError(e, 'Error al iniciar el pago con Bancard.'),
      );
    }
  }

  /// Cobra con una tarjeta guardada. Puede aprobar directo o pedir 3DS.
  static Future<
    ({BancardPaymentReceipt? receipt, BancardCheckoutSession? session3ds})
  >
  chargeWithCard({
    required double amountPyg,
    required String aliasToken,
  }) async {
    try {
      final res = await ApiClient.dio.post(
        '/api/v1/bancard/charge',
        data: {
          'amount_pyg': amountPyg,
          'alias_token': aliasToken,
          'description': 'Recarga Wallet SIPAR',
          'number_of_payments': 1,
        },
      );

      if (res.data['status'] == 'requires_3ds') {
        return (
          receipt: null,
          session3ds: BancardCheckoutSession(
            processId: res.data['process_id'].toString(),
            baseUrl: res.data['bancard_base_url'].toString(),
            shopProcessId: (res.data['shop_process_id'] as num).toInt(),
          ),
        );
      }

      return (
        receipt: BancardPaymentReceipt(
          shopProcessId: (res.data['shop_process_id'] as num).toInt(),
          amount: (num.tryParse(res.data['amount'].toString()) ?? amountPyg)
              .toDouble(),
          responseDescription:
              res.data['response_description']?.toString() ??
              'Transacción aprobada.',
          paymentStatus: 'approved',
          timestamp: DateTime.now(),
        ),
        session3ds: null,
      );
    } on DioException catch (e) {
      throw Exception(_extractError(e, 'El pago con tarjeta fue rechazado.'));
    }
  }

  /// Consulta la confirmación del pago al volver del WebView.
  static Future<BancardPaymentReceipt> getConfirmation(
    int shopProcessId,
  ) async {
    try {
      final res = await ApiClient.dio.post(
        '/api/v1/bancard/confirmations/$shopProcessId',
      );
      return BancardPaymentReceipt(
        shopProcessId: shopProcessId,
        amount: (num.tryParse(res.data['amount']?.toString() ?? '0') ?? 0)
            .toDouble(),
        responseDescription:
            res.data['response_description']?.toString() ?? 'En proceso',
        paymentStatus: res.data['payment_status']?.toString() ?? 'pending',
        timestamp: DateTime.now(),
      );
    } on DioException catch (e) {
      throw Exception(
        _extractError(e, 'No se pudo verificar el estado del pago.'),
      );
    }
  }
}
