# app/api/v1/endpoints/bancard.py
import hashlib
import hmac
import time
import requests
from fastapi import APIRouter, Depends, HTTPException, Request
from fastapi.responses import HTMLResponse
from sqlalchemy.orm import Session
from pydantic import BaseModel

from app.core.config import settings
from app.db.session import get_db
from app.models import models
from app.api import deps
from app.api.v1.endpoints.auth import log_security_event, get_client_ip
from app.api.v1.endpoints.wallet import get_or_create_wallet

router = APIRouter()


class SingleBuyRequest(BaseModel):
    amount_pyg: float
    description: str = "Recarga Wallet SIPAR"


def _md5(text: str) -> str:
    return hashlib.md5(text.encode("utf-8")).hexdigest()


def _format_amount(amount: float) -> str:
    return f"{amount:.2f}"


def _api_url() -> str:
    return settings.BANCARD_API_URL.strip().rstrip("/")


def _public_key() -> str:
    return settings.BANCARD_PUBLIC_KEY.strip()


def _private_key() -> str:
    return settings.BANCARD_PRIVATE_KEY.strip()


def _return_url() -> str:
    return settings.BANCARD_RETURN_URL.strip()


def _cancel_url() -> str:
    return settings.BANCARD_CANCEL_URL.strip()


# 0. PÁGINAS DE RETORNO Y CANCELACIÓN (WebView de Bancard)
@router.get("/return", response_class=HTMLResponse)
def bancard_return_page():
    return (
        "<!DOCTYPE html><html lang='es'><head><meta charset='UTF-8'></head>"
        "<body style='font-family:sans-serif;text-align:center;padding:40px;'>"
        "<h3>Procesando respuesta de Bancard...</h3></body></html>"
    )


@router.get("/cancel", response_class=HTMLResponse)
def bancard_cancel_page():
    return (
        "<!DOCTYPE html><html lang='es'><head><meta charset='UTF-8'></head>"
        "<body style='font-family:sans-serif;text-align:center;padding:40px;'>"
        "<h3>Operación cancelada.</h3></body></html>"
    )


# 1. INICIAR PAGO (Llamado desde la App Móvil Flutter)
@router.post("/single-buy")
def create_single_buy(
    payload: SingleBuyRequest,
    request: Request,
    db: Session = Depends(get_db),
    current_user: models.User = Depends(deps.get_current_active_user),
):
    if payload.amount_pyg <= 0 or payload.amount_pyg > 10000000:
        raise HTTPException(status_code=400, detail="Monto inválido (máx. 10.000.000 ₲).")

    shop_process_id = int(time.time() * 1000) % 2147483647  # Entero único compatible con INT4
    amount_str = _format_amount(payload.amount_pyg)
    currency = "PYG"
    description = payload.description[:20]  # Bancard exige máximo 20 caracteres
    api_url = _api_url()

    token = _md5(f"{_private_key()}{shop_process_id}{amount_str}{currency}")

    body = {
        "public_key": _public_key(),
        "operation": {
            "token": token,
            "shop_process_id": shop_process_id,
            "currency": currency,
            "amount": amount_str,
            "additional_data": "",
            "description": description,
            "return_url": _return_url(),
            "cancel_url": _cancel_url(),
        },
    }

    try:
        res = requests.post(
            f"{api_url}/vpos/api/0.3/single_buy",
            json=body,
            timeout=20,
        )
        data = res.json()
    except Exception as e:
        raise HTTPException(status_code=502, detail=f"Error de conexión con Bancard: {str(e)}")

    if res.status_code != 200 or data.get("status") != "success":
        raise HTTPException(status_code=400, detail=data.get("messages", "Error al iniciar pago en Bancard"))

    process_id = data["process_id"]

    payment = models.BancardPayment(
        shop_process_id=shop_process_id,
        process_id=process_id,
        user_id=current_user.id,
        amount_pyg=payload.amount_pyg,
        currency=currency,
        status="pending",
    )
    db.add(payment)
    db.commit()

    return {
        "status": "success",
        "shop_process_id": shop_process_id,
        "process_id": process_id,
        "bancard_base_url": api_url,
    }


# 2. WEBHOOK DE CONFIRMACIÓN (Llamado por Bancard VPOS)
@router.post("/confirm")
async def bancard_confirm_webhook(request: Request, db: Session = Depends(get_db)):
    payload = await request.json()
    op = payload.get("operation", {})

    shop_process_id = op.get("shop_process_id")
    try:
        shop_process_id_int = int(shop_process_id)
    except (TypeError, ValueError):
        raise HTTPException(status_code=400, detail="shop_process_id inválido")

    amount_str = str(op.get("amount", ""))
    currency = op.get("currency", "PYG")
    received_token = str(op.get("token", ""))
    response_flag = op.get("response", "N")
    response_code = str(op.get("response_code", ""))
    response_desc = op.get("response_description", "")

    expected_token = _md5(f"{_private_key()}{shop_process_id}confirm{amount_str}{currency}")
    if not hmac.compare_digest(received_token, expected_token):
        raise HTTPException(status_code=400, detail="Token de confirmación inválido")

    payment = (
        db.query(models.BancardPayment)
        .filter(models.BancardPayment.shop_process_id == shop_process_id_int)
        .first()
    )

    if payment and payment.status == "pending":
        payment.response_code = response_code
        payment.response_description = response_desc
        payment.ticket_number = str(op.get("ticket_number") or "")
        payment.authorization_number = str(op.get("authorization_number") or "")

        if response_flag == "S" and response_code == "00":
            payment.status = "confirmed"
            wallet = get_or_create_wallet(db, payment.user_id)
            wallet.balance_pyg += float(payment.amount_pyg)
            log_security_event(
                db, "WALLET_BANCARD_TOPUP", f"user_id:{payment.user_id}",
                f"shop_process_id:{shop_process_id}", get_client_ip(request),
                "SUCCESS", f"Recarga Bancard aprobada por {int(payment.amount_pyg):,} ₲", payment.user_id,
            )
        else:
            payment.status = "rejected"
            log_security_event(
                db, "WALLET_BANCARD_REJECTED", f"user_id:{payment.user_id}",
                f"shop_process_id:{shop_process_id}", get_client_ip(request),
                "WARNING", f"Recarga Bancard rechazada ({response_code}): {response_desc}", payment.user_id,
            )
        db.commit()

    # Bancard exige estrictamente HTTP 200 y {"status": "success"} en < 30s
    return {"status": "success"}


# 3. CONSULTAR CONFIRMACIÓN (Llamado por la App al cerrar WebView o para checklist)
@router.post("/confirmations/{shop_process_id}")
def get_single_buy_confirmation(
    shop_process_id: int,
    db: Session = Depends(get_db),
    current_user: models.User = Depends(deps.get_current_active_user),
):
    payment = (
        db.query(models.BancardPayment)
        .filter(
            models.BancardPayment.shop_process_id == shop_process_id,
            models.BancardPayment.user_id == current_user.id,
        )
        .first()
    )
    if not payment:
        raise HTTPException(status_code=404, detail="Pago no encontrado")

    token = _md5(f"{_private_key()}{shop_process_id}get_confirmation")
    body = {
        "public_key": _public_key(),
        "operation": {
            "token": token,
            "shop_process_id": shop_process_id,
        },
    }

    try:
        res = requests.post(
            f"{_api_url()}/vpos/api/0.3/single_buy/confirmations",
            json=body,
            timeout=20,
        )
        data = res.json()
    except Exception as e:
        raise HTTPException(status_code=502, detail=f"Error de conexión con Bancard: {str(e)}")

    # Retornamos solo los campos permitidos por Bancard para mostrar al usuario
    conf = data.get("confirmation", {})
    return {
        "status": data.get("status"),
        "shop_process_id": shop_process_id,
        "amount": conf.get("amount") or payment.amount_pyg,
        "response_description": conf.get("response_description") or (payment.response_description if payment.response_description else "Pendiente"),
        "payment_status": payment.status,
    }


# 4. ROLLBACK / REVERSA (Obligatorio para checklist de Bancard)
@router.post("/rollback/{shop_process_id}")
def rollback_single_buy(
    shop_process_id: int,
    request: Request,
    db: Session = Depends(get_db),
    current_user: models.User = Depends(deps.get_current_active_user),
):
    payment = (
        db.query(models.BancardPayment)
        .filter(
            models.BancardPayment.shop_process_id == shop_process_id,
            models.BancardPayment.user_id == current_user.id,
        )
        .first()
    )
    if not payment:
        raise HTTPException(status_code=404, detail="Pago no encontrado")

    token = _md5(f"{_private_key()}{shop_process_id}rollback0.00")
    body = {
        "public_key": _public_key(),
        "operation": {
            "token": token,
            "shop_process_id": shop_process_id,
        },
    }

    try:
        res = requests.post(
            f"{_api_url()}/vpos/api/0.3/single_buy/rollback",
            json=body,
            timeout=20,
        )
        data = res.json()
    except Exception as e:
        raise HTTPException(status_code=502, detail=f"Error de conexión con Bancard: {str(e)}")

    if data.get("status") == "success" and payment.status == "confirmed":
        wallet = get_or_create_wallet(db, payment.user_id)
        wallet.balance_pyg = max(0.0, wallet.balance_pyg - float(payment.amount_pyg))
        payment.status = "rolled_back"
        db.commit()
        log_security_event(
            db, "WALLET_BANCARD_ROLLBACK", current_user.email,
            f"shop_process_id:{shop_process_id}", get_client_ip(request),
            "WARNING", f"Rollback ejecutado por {int(payment.amount_pyg):,} ₲", current_user.id,
        )

    return data


# ==========================================
# GESTIÓN DE TARJETAS Y PAGO CON TOKEN
# ==========================================

class CardNewRequest(BaseModel):
    user_cell_phone: str = "0981000000"


class ChargeCardRequest(BaseModel):
    amount_pyg: float
    alias_token: str
    description: str = "Recarga Wallet SIPAR"
    number_of_payments: int = 1


class DeleteCardRequest(BaseModel):
    alias_token: str


# 5. INICIAR CATASTRO DE TARJETA (cards/new)
@router.post("/cards/new")
def request_new_card(
    payload: CardNewRequest,
    current_user: models.User = Depends(deps.get_current_active_user),
):
    card_id = int(time.time() * 1000) % 2147483647
    user_id = current_user.id
    api_url = _api_url()
    return_url = _return_url()
    token = _md5(f"{_private_key()}{card_id}{user_id}request_new_card")

    body = {
        "public_key": _public_key(),
        "operation": {
            "token": token,
            "card_id": card_id,
            "user_id": user_id,
            "user_cell_phone": payload.user_cell_phone,
            "user_mail": current_user.email,
            "return_url": return_url,
        },
    }

    try:
        res = requests.post(
            f"{api_url}/vpos/api/0.3/cards/new",
            json=body,
            timeout=20,
        )
        data = res.json()
    except Exception as e:
        raise HTTPException(status_code=502, detail=f"Error de conexión con Bancard: {str(e)}")

    print(
        f"[BANCARD CARDS NEW] env={settings.BANCARD_ENV} user_id={user_id} "
        f"card_id={card_id} return_url={return_url} status={res.status_code} data={data}"
    )

    if res.status_code != 200 or data.get("status") != "success":
        raise HTTPException(status_code=400, detail=data.get("messages", "Error al iniciar registro de tarjeta"))

    return {
        "status": "success",
        "process_id": data["process_id"],
        "bancard_base_url": api_url,
    }


# 6. LISTAR TARJETAS CATASTRADAS DEL USUARIO (users_cards)
@router.get("/cards")
def get_user_cards(
    current_user: models.User = Depends(deps.get_current_active_user),
):
    user_id = current_user.id
    token = _md5(f"{_private_key()}{user_id}request_user_cards")

    body = {
        "public_key": _public_key(),
        "operation": {
            "token": token,
        },
    }

    try:
        res = requests.post(
            f"{_api_url()}/vpos/api/0.3/users/{user_id}/cards",
            json=body,
            timeout=20,
        )
        data = res.json()
    except Exception as e:
        raise HTTPException(status_code=502, detail=f"Error de conexión con Bancard: {str(e)}")

    print(f"[BANCARD GET CARDS] env={settings.BANCARD_ENV} user_id={user_id} status={res.status_code} data={data}")

    if res.status_code != 200 or data.get("status") != "success":
        raise HTTPException(
            status_code=400,
            detail=data.get("messages") or data,
        )

    return {"status": "success", "cards": data.get("cards", [])}


# 7. PAGAR CON TARJETA GUARDADA (charge + soporte 3DS)
@router.post("/charge")
def charge_with_token(
    payload: ChargeCardRequest,
    request: Request,
    db: Session = Depends(get_db),
    current_user: models.User = Depends(deps.get_current_active_user),
):
    if payload.amount_pyg <= 0 or payload.amount_pyg > 10000000:
        raise HTTPException(status_code=400, detail="Monto inválido (máx. 10.000.000 ₲).")

    shop_process_id = int(time.time() * 1000) % 2147483647
    amount_str = _format_amount(payload.amount_pyg)
    currency = "PYG"
    api_url = _api_url()
    token = _md5(
        f"{_private_key()}{shop_process_id}charge{amount_str}{currency}{payload.alias_token}"
    )

    body = {
        "public_key": _public_key(),
        "operation": {
            "token": token,
            "shop_process_id": shop_process_id,
            "amount": amount_str,
            "number_of_payments": payload.number_of_payments,
            "currency": currency,
            "additional_data": "",
            "description": payload.description[:20],
            "return_url": _return_url(),
            "alias_token": payload.alias_token,
            "extra_response_attributes": ["confirmation.process_id"],
        },
    }

    payment = models.BancardPayment(
        shop_process_id=shop_process_id,
        user_id=current_user.id,
        amount_pyg=payload.amount_pyg,
        currency=currency,
        status="pending",
    )
    db.add(payment)
    db.commit()

    try:
        res = requests.post(
            f"{api_url}/vpos/api/0.3/charge",
            json=body,
            timeout=25,
        )
        data = res.json()
    except Exception as e:
        raise HTTPException(status_code=502, detail=f"Error de conexión con Bancard: {str(e)}")

    op = data.get("operation") or data.get("confirmation") or {}

    # Caso 3DS: Bancard devuelve process_id para levantar el iframe de verificación
    if op.get("process_id"):
        payment.process_id = op["process_id"]
        db.commit()
        return {
            "status": "requires_3ds",
            "shop_process_id": shop_process_id,
            "process_id": op["process_id"],
            "bancard_base_url": api_url,
        }

    # Caso cobro directo sin 3DS
    if op.get("response") == "S" and str(op.get("response_code")) == "00":
        payment.status = "confirmed"
        payment.response_code = "00"
        payment.response_description = op.get("response_description", "Transacción aprobada.")
        payment.ticket_number = str(op.get("ticket_number") or "")
        payment.authorization_number = str(op.get("authorization_number") or "")
        wallet = get_or_create_wallet(db, current_user.id)
        wallet.balance_pyg += float(payload.amount_pyg)
        db.commit()
        log_security_event(
            db, "WALLET_BANCARD_CHARGE", current_user.email,
            f"shop_process_id:{shop_process_id}", get_client_ip(request),
            "SUCCESS", f"Recarga con tarjeta guardada por {int(payload.amount_pyg):,} ₲", current_user.id,
        )
        return {
            "status": "approved",
            "shop_process_id": shop_process_id,
            "amount": payload.amount_pyg,
            "response_description": payment.response_description,
        }

    payment.status = "rejected"
    payment.response_code = str(op.get("response_code") or "")
    payment.response_description = op.get("response_description", "Pago rechazado.")
    db.commit()
    raise HTTPException(status_code=400, detail=payment.response_description)


# 8. ELIMINAR TARJETA CATASTRADA (delete)
@router.delete("/cards")
def delete_user_card(
    payload: DeleteCardRequest,
    current_user: models.User = Depends(deps.get_current_active_user),
):
    user_id = current_user.id
    token = _md5(f"{_private_key()}delete_card{user_id}{payload.alias_token}")

    body = {
        "public_key": _public_key(),
        "operation": {
            "token": token,
            "alias_token": payload.alias_token,
        },
    }

    try:
        res = requests.delete(
            f"{_api_url()}/vpos/api/0.3/users/{user_id}/cards",
            json=body,
            timeout=20,
        )
        data = res.json()
    except Exception as e:
        raise HTTPException(status_code=502, detail=f"Error de conexión con Bancard: {str(e)}")

    if res.status_code != 200 or data.get("status") != "success":
        raise HTTPException(status_code=400, detail=data.get("messages", "No se pudo eliminar la tarjeta"))

    return {"status": "success"}
