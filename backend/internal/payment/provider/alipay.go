package provider

import (
	"context"
	"fmt"
	"math"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/Wei-Shaw/sub2api/internal/payment"
	infraerrors "github.com/Wei-Shaw/sub2api/internal/pkg/errors"
	"github.com/smartwalle/alipay/v3"
)

// Alipay product codes.
const (
	alipayProductCodePreCreate = "FACE_TO_FACE_PAYMENT"
	alipayProductCodeWapPay    = "QUICK_WAP_WAY"
	alipayProductCodePagePay   = "FAST_INSTANT_TRADE_PAY"
)

// Alipay response constants.
const (
	alipayFundChangeYes    = "Y"
	alipayErrTradeNotExist = "ACQ.TRADE_NOT_EXIST"
	alipayRefundStatusSucc = "REFUND_SUCCESS"
	alipayRefundRequestSep = "-refund-"
	// 支付宝提示退款发起后过早查询可能查不到、之后又处理成功；超过该时长仍无记录才判定失败。
	alipayRefundQueryNotFoundGrace = 10 * time.Minute
	alipayEnvironmentSandbox       = "sandbox"
	alipayEnvironmentProduction    = "production"
)

var (
	alipayTradeWapPay = func(client *alipay.Client, param alipay.TradeWapPay) (*url.URL, error) {
		return client.TradeWapPay(param)
	}
	alipayTradePreCreate = func(ctx context.Context, client *alipay.Client, param alipay.TradePreCreate) (*alipay.TradePreCreateRsp, error) {
		return client.TradePreCreate(ctx, param)
	}
	alipayTradePagePay = func(client *alipay.Client, param alipay.TradePagePay) (*url.URL, error) {
		return client.TradePagePay(param)
	}
	alipayTradeRefund = func(ctx context.Context, client *alipay.Client, param alipay.TradeRefund) (*alipay.TradeRefundRsp, error) {
		return client.TradeRefund(ctx, param)
	}
	alipayTradeFastPayRefundQuery = func(ctx context.Context, client *alipay.Client, param alipay.TradeFastPayRefundQuery) (*alipay.TradeFastPayRefundQueryRsp, error) {
		return client.TradeFastPayRefundQuery(ctx, param)
	}
	alipayTradeQuery = func(ctx context.Context, client *alipay.Client, param alipay.TradeQuery) (*alipay.TradeQueryRsp, error) {
		return client.TradeQuery(ctx, param)
	}
)

// Alipay implements payment.Provider and payment.CancelableProvider using the smartwalle/alipay SDK.
type Alipay struct {
	instanceID string
	config     map[string]string // environment, appId, privateKey, publicKey, sellerId/sellerEmail, notifyUrl, returnUrl

	mu     sync.Mutex
	client *alipay.Client
}

// NewAlipay creates a new Alipay provider instance.
func NewAlipay(instanceID string, config map[string]string) (*Alipay, error) {
	required := []string{"environment", "appId", "privateKey"}
	for _, k := range required {
		if strings.TrimSpace(config[k]) == "" {
			return nil, fmt.Errorf("alipay config missing required key: %s", k)
		}
	}
	cfg := make(map[string]string, len(config))
	for key, value := range config {
		cfg[key] = strings.TrimSpace(value)
	}
	environment := strings.ToLower(cfg["environment"])
	if environment != alipayEnvironmentSandbox && environment != alipayEnvironmentProduction {
		return nil, fmt.Errorf("alipay config environment must be sandbox or production")
	}
	cfg["environment"] = environment
	if cfg["sellerId"] == "" && cfg["sellerEmail"] == "" {
		return nil, fmt.Errorf("alipay config requires sellerId or sellerEmail")
	}
	return &Alipay{
		instanceID: instanceID,
		config:     cfg,
	}, nil
}

func (a *Alipay) getClient() (*alipay.Client, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.client != nil {
		return a.client, nil
	}
	client, err := alipay.New(
		a.config["appId"],
		a.config["privateKey"],
		alipayUsesProductionGateway(a.config["environment"]),
	)
	if err != nil {
		return nil, fmt.Errorf("alipay init client: %w", err)
	}
	pubKey := a.config["publicKey"]
	if pubKey == "" {
		pubKey = a.config["alipayPublicKey"]
	}
	if pubKey == "" {
		return nil, fmt.Errorf("alipay config missing required key: publicKey (or alipayPublicKey)")
	}
	if err := client.LoadAliPayPublicKey(pubKey); err != nil {
		return nil, fmt.Errorf("alipay load public key: %w", err)
	}
	a.client = client
	return a.client, nil
}

func alipayUsesProductionGateway(environment string) bool {
	return strings.EqualFold(strings.TrimSpace(environment), alipayEnvironmentProduction)
}

func (a *Alipay) Name() string        { return "Alipay" }
func (a *Alipay) ProviderKey() string { return payment.TypeAlipay }
func (a *Alipay) SupportedTypes() []payment.PaymentType {
	return []payment.PaymentType{payment.TypeAlipay}
}

func (a *Alipay) MerchantIdentityMetadata() map[string]string {
	if a == nil {
		return nil
	}
	appID := strings.TrimSpace(a.config["appId"])
	if appID == "" {
		return nil
	}
	metadata := map[string]string{
		"app_id":      appID,
		"environment": strings.ToLower(strings.TrimSpace(a.config["environment"])),
	}
	if sellerID := strings.TrimSpace(a.config["sellerId"]); sellerID != "" {
		metadata["seller_id"] = sellerID
	}
	if sellerEmail := strings.TrimSpace(a.config["sellerEmail"]); sellerEmail != "" {
		metadata["seller_email"] = sellerEmail
	}
	return metadata
}

// CreatePayment creates an Alipay payment using the following routing:
//   - Mobile (H5), default: alipay.trade.wap.pay — browser redirect into Alipay.
//   - Mobile with AlipayMobilePrecreate: alipay.trade.precreate — return the
//     dynamic QR payload so the frontend can open it through the Alipay app.
//   - Desktop, default: prefer alipay.trade.precreate (FACE_TO_FACE_PAYMENT) to
//     get a scannable QR payload. If precreate is unavailable for the merchant,
//     fall back to alipay.trade.page.pay and expose pay_url only — the frontend
//     opens the Alipay checkout in a new tab.
//   - Desktop, paymentMode == "redirect": skip precreate and go straight to
//     alipay.trade.page.pay so the frontend always opens the Alipay checkout
//     in a new tab. Use this when the merchant has not enabled FACE_TO_FACE_PAYMENT.
//
// Note: alipay.trade.page.pay returns a checkout page URL, not a scannable
// payment QR. Never expose it via the QRCode field.
func (a *Alipay) CreatePayment(ctx context.Context, req payment.CreatePaymentRequest) (*payment.CreatePaymentResponse, error) {
	client, err := a.getClient()
	if err != nil {
		return nil, err
	}

	notifyURL := a.config["notifyUrl"]
	if req.NotifyURL != "" {
		notifyURL = req.NotifyURL
	}
	returnURL := a.config["returnUrl"]
	if req.ReturnURL != "" {
		returnURL = req.ReturnURL
	}

	if req.IsMobile {
		if req.AlipayMobilePrecreate {
			return a.createPrecreateTrade(ctx, client, req, notifyURL)
		}
		return a.createWapTrade(client, req, notifyURL, returnURL)
	}
	return a.createDesktopTrade(ctx, client, req, notifyURL, returnURL)
}

func (a *Alipay) createWapTrade(client *alipay.Client, req payment.CreatePaymentRequest, notifyURL, returnURL string) (*payment.CreatePaymentResponse, error) {
	param := alipay.TradeWapPay{}
	param.OutTradeNo = req.OrderID
	param.TotalAmount = req.Amount
	param.Subject = req.Subject
	param.ProductCode = alipayProductCodeWapPay
	param.NotifyURL = notifyURL
	param.ReturnURL = returnURL

	payURL, err := alipayTradeWapPay(client, param)
	if err != nil {
		return nil, fmt.Errorf("alipay TradeWapPay: %w", err)
	}
	return &payment.CreatePaymentResponse{
		TradeNo:    req.OrderID,
		PayURL:     payURL.String(),
		PaymentEnv: a.config["environment"],
	}, nil
}

func (a *Alipay) createDesktopTrade(ctx context.Context, client *alipay.Client, req payment.CreatePaymentRequest, notifyURL, returnURL string) (*payment.CreatePaymentResponse, error) {
	// Explicit redirect mode: merchant opted into "always open the Alipay
	// checkout page in a new tab" via the provider instance's payment_mode.
	// Skip precreate to avoid a wasted API call.
	if strings.EqualFold(strings.TrimSpace(a.config["paymentMode"]), "redirect") {
		return a.createPagePayTrade(client, req, notifyURL, returnURL)
	}

	resp, precreateErr := a.createPrecreateTrade(ctx, client, req, notifyURL)
	if precreateErr == nil {
		return resp, nil
	}

	resp, pagePayErr := a.createPagePayTrade(client, req, notifyURL, returnURL)
	if pagePayErr == nil {
		return resp, nil
	}

	return nil, fmt.Errorf("alipay desktop payment failed: precreate=%v; pagepay=%w", precreateErr, pagePayErr)
}

func (a *Alipay) createPrecreateTrade(ctx context.Context, client *alipay.Client, req payment.CreatePaymentRequest, notifyURL string) (*payment.CreatePaymentResponse, error) {
	param := alipay.TradePreCreate{}
	param.OutTradeNo = req.OrderID
	param.TotalAmount = req.Amount
	param.Subject = req.Subject
	param.ProductCode = alipayProductCodePreCreate
	param.NotifyURL = notifyURL

	rsp, err := alipayTradePreCreate(ctx, client, param)
	if err != nil {
		return nil, fmt.Errorf("alipay TradePreCreate: %w", err)
	}
	if rsp == nil {
		return nil, fmt.Errorf("alipay TradePreCreate: empty response")
	}
	if rsp.IsFailure() {
		return nil, fmt.Errorf("alipay TradePreCreate failed: %s", rsp.Error.Error())
	}
	if strings.TrimSpace(rsp.QRCode) == "" {
		return nil, fmt.Errorf("alipay TradePreCreate: empty qr_code")
	}

	return &payment.CreatePaymentResponse{
		TradeNo:    req.OrderID,
		QRCode:     rsp.QRCode,
		PaymentEnv: a.config["environment"],
	}, nil
}

func (a *Alipay) createPagePayTrade(client *alipay.Client, req payment.CreatePaymentRequest, notifyURL, returnURL string) (*payment.CreatePaymentResponse, error) {
	param := alipay.TradePagePay{}
	param.OutTradeNo = req.OrderID
	param.TotalAmount = req.Amount
	param.Subject = req.Subject
	param.ProductCode = alipayProductCodePagePay
	param.NotifyURL = notifyURL
	param.ReturnURL = returnURL

	payURL, err := alipayTradePagePay(client, param)
	if err != nil {
		return nil, fmt.Errorf("alipay TradePagePay: %w", err)
	}
	// Only PayURL is exposed: alipay.trade.page.pay returns a checkout page URL
	// that must be opened in a browser, not a scannable payment QR. Setting it
	// as QRCode would let the frontend render an unscannable image.
	return &payment.CreatePaymentResponse{
		TradeNo:    req.OrderID,
		PayURL:     payURL.String(),
		PaymentEnv: a.config["environment"],
	}, nil
}

// QueryOrder queries the trade status via Alipay.
func (a *Alipay) QueryOrder(ctx context.Context, tradeNo string) (*payment.QueryOrderResponse, error) {
	client, err := a.getClient()
	if err != nil {
		return nil, err
	}

	result, err := alipayTradeQuery(ctx, client, alipay.TradeQuery{OutTradeNo: tradeNo})
	if err != nil {
		if isTradeNotExist(err) {
			return &payment.QueryOrderResponse{
				TradeNo: tradeNo,
				Status:  payment.ProviderStatusPending,
			}, nil
		}
		return nil, fmt.Errorf("alipay TradeQuery: %w", err)
	}
	if result == nil {
		return nil, fmt.Errorf("alipay TradeQuery: empty response")
	}
	if result.IsFailure() {
		return nil, fmt.Errorf("alipay TradeQuery failed: %w", result.Error)
	}
	if result.OutTradeNo != "" && result.OutTradeNo != tradeNo {
		return nil, fmt.Errorf("alipay TradeQuery out_trade_no mismatch: expected %s, got %s", tradeNo, result.OutTradeNo)
	}

	status := payment.ProviderStatusPending
	switch result.TradeStatus {
	case alipay.TradeStatusSuccess, alipay.TradeStatusFinished:
		status = payment.ProviderStatusPaid
	case alipay.TradeStatusClosed:
		status = payment.ProviderStatusFailed
	}

	amount := 0.0
	if strings.TrimSpace(result.TotalAmount) != "" ||
		strings.TrimSpace(result.ReceiptAmount) != "" ||
		strings.TrimSpace(result.BuyerPayAmount) != "" ||
		strings.TrimSpace(result.InvoiceAmount) != "" {
		amount, err = parseAlipayAmount(
			result.TotalAmount,
			result.ReceiptAmount,
			result.BuyerPayAmount,
			result.InvoiceAmount,
		)
		if err != nil {
			return nil, fmt.Errorf("alipay parse amount: %w", err)
		}
	} else if status == payment.ProviderStatusPaid {
		return nil, fmt.Errorf("alipay paid query is missing amount")
	}

	return &payment.QueryOrderResponse{
		TradeNo:  result.TradeNo,
		Status:   status,
		Amount:   amount,
		PaidAt:   result.SendPayDate,
		Metadata: a.MerchantIdentityMetadata(),
	}, nil
}

// VerifyNotification decodes and verifies an Alipay async notification.
func (a *Alipay) VerifyNotification(ctx context.Context, rawBody string, _ map[string]string) (*payment.PaymentNotification, error) {
	client, err := a.getClient()
	if err != nil {
		return nil, err
	}

	values, err := url.ParseQuery(rawBody)
	if err != nil {
		return nil, fmt.Errorf("alipay parse notification: %w", err)
	}

	notification, err := client.DecodeNotification(ctx, values)
	if err != nil {
		return nil, fmt.Errorf("alipay verify notification: %w", err)
	}
	if err := a.validateNotificationIdentity(notification); err != nil {
		return nil, err
	}

	status := payment.ProviderStatusFailed
	if notification.TradeStatus == alipay.TradeStatusSuccess || notification.TradeStatus == alipay.TradeStatusFinished {
		status = payment.ProviderStatusSuccess
	}

	amount, err := strconv.ParseFloat(notification.TotalAmount, 64)
	if err != nil {
		amount, err = parseAlipayAmount(
			notification.TotalAmount,
			notification.ReceiptAmount,
			notification.BuyerPayAmount,
		)
		if err != nil {
			return nil, fmt.Errorf("alipay parse notification amount: %w", err)
		}
	}

	metadata := a.MerchantIdentityMetadata()
	metadata["app_id"] = strings.TrimSpace(notification.AppId)
	metadata["seller_id"] = strings.TrimSpace(notification.SellerId)
	metadata["seller_email"] = strings.TrimSpace(notification.SellerEmail)

	return &payment.PaymentNotification{
		TradeNo:  notification.TradeNo,
		OrderID:  notification.OutTradeNo,
		Amount:   amount,
		Status:   status,
		RawData:  rawBody,
		Metadata: metadata,
	}, nil
}

// Refund requests a refund through Alipay.
func (a *Alipay) Refund(ctx context.Context, req payment.RefundRequest) (*payment.RefundResponse, error) {
	client, err := a.getClient()
	if err != nil {
		return nil, err
	}

	outRequestNo := fmt.Sprintf("%s%s%s", req.OrderID, alipayRefundRequestSep, alipayRefundRequestNoSuffix(req.Amount))
	result, err := alipayTradeRefund(ctx, client, alipay.TradeRefund{
		OutTradeNo:   req.OrderID,
		RefundAmount: req.Amount,
		RefundReason: req.Reason,
		OutRequestNo: outRequestNo,
	})
	if err != nil {
		return nil, fmt.Errorf("alipay TradeRefund: %w", err)
	}
	if result == nil {
		return nil, fmt.Errorf("alipay TradeRefund: empty response")
	}

	refundStatus := payment.ProviderStatusPending
	if result.FundChange == alipayFundChangeYes {
		refundStatus = payment.ProviderStatusSuccess
	}

	// fund_change != Y 时需凭退款请求号查询终态，因此 RefundID 记录 out_request_no。
	return &payment.RefundResponse{
		RefundID: outRequestNo,
		Status:   refundStatus,
	}, nil
}

// alipayRefundRequestNoSuffix 生成跨重试稳定的 out_request_no 后缀。
// 支付宝把相同的 out_request_no 视为同一次退款请求；如果重试换号，
// "网关已受理但返回错误"后的重试会变成第二笔真实退款。
// 与 wxpayRefundID 一致，用金额区分同一订单的不同退款金额。
func alipayRefundRequestNoSuffix(amount string) string {
	normalized := strings.NewReplacer(".", "", "-", "").Replace(strings.TrimSpace(amount))
	if normalized == "" {
		return "0"
	}
	return normalized
}

// QueryRefund 通过 alipay.trade.fastpay.refund.query 查询退款终态。refund_status 为 REFUND_SUCCESS
// 表示成功；退款发起超过宽限期仍查不到记录表示支付宝未受理或退款失败；其余情况视为仍在处理中。
func (a *Alipay) QueryRefund(ctx context.Context, req payment.RefundQueryRequest) (*payment.RefundResponse, error) {
	orderID := strings.TrimSpace(req.OrderID)
	outRequestNo := strings.TrimSpace(req.RefundID)
	// 旧版本把支付宝交易号记为 RefundID，无法据此查询退款请求，只能人工核实。
	if orderID == "" || !strings.HasPrefix(outRequestNo, orderID+alipayRefundRequestSep) {
		return nil, infraerrors.BadRequest("REFUND_QUERY_UNSUPPORTED", "this refund was issued without a queryable refund request number; please verify manually")
	}
	client, err := a.getClient()
	if err != nil {
		return nil, err
	}
	result, err := alipayTradeFastPayRefundQuery(ctx, client, alipay.TradeFastPayRefundQuery{
		OutTradeNo:   orderID,
		OutRequestNo: outRequestNo,
	})
	if err != nil {
		return nil, fmt.Errorf("alipay query refund: %w", err)
	}
	if result == nil {
		return nil, fmt.Errorf("alipay query refund: empty response")
	}
	// SDK 对带签名的业务失败响应（如 ACQ.SYSTEM_ERROR）不返回 error，字段为空；
	// 不检查错误码会被误判为"无退款记录"而失败收尾。
	if result.IsFailure() {
		return nil, fmt.Errorf("alipay query refund: %w", result.Error)
	}

	status := payment.ProviderStatusPending
	switch {
	case strings.TrimSpace(result.RefundStatus) == alipayRefundStatusSucc:
		status = payment.ProviderStatusSuccess
	case strings.TrimSpace(result.OutRequestNo) == "" && strings.TrimSpace(result.RefundAmount) == "" &&
		alipayRefundAbsenceIsFinal(req.RequestedAt, time.Now()):
		status = payment.ProviderStatusFailed
	}
	return &payment.RefundResponse{RefundID: outRequestNo, Status: status}, nil
}

func alipayRefundAbsenceIsFinal(requestedAt, now time.Time) bool {
	return !requestedAt.IsZero() && now.Sub(requestedAt) >= alipayRefundQueryNotFoundGrace
}

// CancelPayment closes a pending trade on Alipay.
func (a *Alipay) CancelPayment(ctx context.Context, tradeNo string) error {
	client, err := a.getClient()
	if err != nil {
		return err
	}

	_, err = client.TradeClose(ctx, alipay.TradeClose{OutTradeNo: tradeNo})
	if err != nil {
		if isTradeNotExist(err) {
			return nil
		}
		return fmt.Errorf("alipay TradeClose: %w", err)
	}
	return nil
}

func isTradeNotExist(err error) bool {
	if err == nil {
		return false
	}
	return strings.Contains(err.Error(), alipayErrTradeNotExist)
}

func parseAlipayAmount(values ...string) (float64, error) {
	for _, raw := range values {
		raw = strings.TrimSpace(raw)
		if raw == "" {
			continue
		}
		amount, err := strconv.ParseFloat(raw, 64)
		if err == nil {
			return amount, nil
		}
	}
	return 0, fmt.Errorf("no valid amount field")
}

func (a *Alipay) validateNotificationIdentity(notification *alipay.Notification) error {
	if notification == nil {
		return fmt.Errorf("alipay notification is empty")
	}
	if !strings.EqualFold(strings.TrimSpace(notification.AppId), strings.TrimSpace(a.config["appId"])) {
		return fmt.Errorf("alipay app_id mismatch")
	}
	if expected := strings.TrimSpace(a.config["sellerId"]); expected != "" &&
		!strings.EqualFold(strings.TrimSpace(notification.SellerId), expected) {
		return fmt.Errorf("alipay seller_id mismatch")
	}
	if expected := strings.TrimSpace(a.config["sellerEmail"]); expected != "" {
		actual := strings.TrimSpace(notification.SellerEmail)
		// Alipay may omit seller_email from a signed notification even when the
		// merchant has both Seller ID and email configured. In that case the
		// verified Seller ID is sufficient. If Alipay does include an email, it
		// must match the configured identity.
		if actual != "" && !strings.EqualFold(actual, expected) {
			return fmt.Errorf("alipay seller_email mismatch")
		}
		if actual == "" && strings.TrimSpace(a.config["sellerId"]) == "" {
			return fmt.Errorf("alipay seller_email missing")
		}
	}
	return nil
}

// ConfirmNotification independently queries the same out_trade_no and requires
// a paid status, the same Alipay trade number, and the same amount before the
// notification can trigger fulfillment.
func (a *Alipay) ConfirmNotification(ctx context.Context, notification *payment.PaymentNotification) error {
	if notification == nil || strings.TrimSpace(notification.OrderID) == "" {
		return fmt.Errorf("alipay confirmation missing out_trade_no")
	}
	queried, err := a.QueryOrder(ctx, notification.OrderID)
	if err != nil {
		return fmt.Errorf("alipay confirm notification: %w", err)
	}
	if queried.Status != payment.ProviderStatusPaid {
		return fmt.Errorf("alipay query status is not paid: %s", queried.Status)
	}
	if queried.TradeNo != "" && notification.TradeNo != "" && queried.TradeNo != notification.TradeNo {
		return fmt.Errorf("alipay trade_no mismatch: notification=%s query=%s", notification.TradeNo, queried.TradeNo)
	}
	if math.Abs(queried.Amount-notification.Amount) > 0.005 {
		return fmt.Errorf("alipay amount mismatch: notification=%s query=%s",
			strconv.FormatFloat(notification.Amount, 'f', -1, 64),
			strconv.FormatFloat(queried.Amount, 'f', -1, 64))
	}
	return nil
}

// Ensure interface compliance.
var (
	_ payment.Provider                 = (*Alipay)(nil)
	_ payment.CancelableProvider       = (*Alipay)(nil)
	_ payment.RefundQueryProvider      = (*Alipay)(nil)
	_ payment.MerchantIdentityProvider = (*Alipay)(nil)
	_ payment.NotificationConfirmer    = (*Alipay)(nil)
)
