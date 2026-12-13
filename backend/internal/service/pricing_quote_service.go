package service

import (
	"context"
	"math"
	"strings"
)

// PricingQuoteService is the single retail-price calculation layer used by
// public catalogs, authenticated pricing pages, and request billing.
//
// Token models use the reference catalog (LiteLLM, then built-in fallback)
// multiplied by the effective user/group rate. Group and channel token price
// overrides remain stored for compatibility and non-token billing, but are not
// consulted by the reference-only resolver.
type PricingQuoteService struct {
	billingService *BillingService
	resolver       *ModelPricingResolver
}

func NewPricingQuoteService(billingService *BillingService, resolver *ModelPricingResolver) *PricingQuoteService {
	return &PricingQuoteService{
		billingService: billingService,
		resolver:       resolver,
	}
}

// ResolveContextPricingSchedule probes the same billing path used for token
// charges. The returned schedule deliberately has a rate multiplier of 1; the
// caller applies the viewer's effective retail rate exactly once.
func (s *PricingQuoteService) ResolveContextPricingSchedule(
	ctx context.Context,
	group *Group,
	model string,
	platform string,
) (*ContextPricingSchedule, error) {
	if s == nil || s.billingService == nil || s.resolver == nil {
		return nil, ErrModelPricingUnavailable
	}
	return s.billingService.ResolveContextPricingSchedule(ctx, s.resolver, ContextPricingScheduleInput{
		Model:    model,
		Group:    group,
		Platform: platform,
	})
}

// EffectiveRate returns the multiplier that request billing uses for the
// supplied model mode. User overrides take precedence over the group default;
// independent image/video rates override both for those billing modes.
func (s *PricingQuoteService) EffectiveRate(group *Group, userRate *float64, billingMode BillingMode) float64 {
	if group == nil {
		if userRate != nil {
			return nonNegativeFinite(*userRate, 1)
		}
		return 1
	}

	rate := group.RateMultiplier
	if userRate != nil {
		rate = *userRate
	}
	switch billingMode {
	case BillingModeImage:
		if group.ImageRateIndependent {
			rate = group.ImageRateMultiplier
		}
	case BillingModeVideo:
		if group.VideoRateIndependent {
			rate = group.VideoRateMultiplier
		}
	}
	return nonNegativeFinite(rate, 1)
}

// ApplyViewerRates converts reference/base unit prices into final retail unit
// prices. The API returns these values so every frontend renders the same
// amount without applying a multiplier independently.
func (s *PricingQuoteService) ApplyViewerRates(groups []PlazaGroup, userRates map[int64]float64) []PlazaGroup {
	out := make([]PlazaGroup, len(groups))
	for i := range groups {
		out[i] = groups[i]
		out[i].Models = append([]PlazaModel(nil), groups[i].Models...)
		var userRate *float64
		if rate, ok := userRates[groups[i].ID]; ok {
			value := rate
			userRate = &value
		}
		group := groupFromPlazaGroup(&out[i])
		for j := range out[i].Models {
			model := &out[i].Models[j]
			mode := pricingMode(model.Pricing)
			rate := s.EffectiveRate(group, userRate, mode)
			model.Pricing = ScalePricing(model.Pricing, rate)
		}
	}
	return out
}

// ScalePricing clones a price card and multiplies every absolute monetary
// field by rate. Relative interval multipliers are preserved because the
// frontend resolves them against the already-scaled base fields.
func ScalePricing(p *ChannelModelPricing, rate float64) *ChannelModelPricing {
	if p == nil {
		return nil
	}
	rate = nonNegativeFinite(rate, 1)
	out := p.Clone()
	out.InputPrice = scaleFloatPointer(p.InputPrice, rate)
	out.OutputPrice = scaleFloatPointer(p.OutputPrice, rate)
	out.CacheWritePrice = scaleFloatPointer(p.CacheWritePrice, rate)
	out.CacheWrite1hPrice = scaleFloatPointer(p.CacheWrite1hPrice, rate)
	out.CacheWrite12hPrice = scaleFloatPointer(p.CacheWrite12hPrice, rate)
	out.CacheReadPrice = scaleFloatPointer(p.CacheReadPrice, rate)
	out.ImageInputPrice = scaleFloatPointer(p.ImageInputPrice, rate)
	out.ImageOutputPrice = scaleFloatPointer(p.ImageOutputPrice, rate)
	out.PerRequestPrice = scaleFloatPointer(p.PerRequestPrice, rate)
	for i := range out.Intervals {
		out.Intervals[i].InputPrice = scaleFloatPointer(out.Intervals[i].InputPrice, rate)
		out.Intervals[i].OutputPrice = scaleFloatPointer(out.Intervals[i].OutputPrice, rate)
		out.Intervals[i].CacheWritePrice = scaleFloatPointer(out.Intervals[i].CacheWritePrice, rate)
		out.Intervals[i].CacheWrite1hPrice = scaleFloatPointer(out.Intervals[i].CacheWrite1hPrice, rate)
		out.Intervals[i].CacheWrite12hPrice = scaleFloatPointer(out.Intervals[i].CacheWrite12hPrice, rate)
		out.Intervals[i].CacheReadPrice = scaleFloatPointer(out.Intervals[i].CacheReadPrice, rate)
		out.Intervals[i].PerRequestPrice = scaleFloatPointer(out.Intervals[i].PerRequestPrice, rate)
	}
	return &out
}

func pricingMode(p *ChannelModelPricing) BillingMode {
	if p == nil || strings.TrimSpace(string(p.BillingMode)) == "" {
		return BillingModeToken
	}
	return BillingMode(strings.TrimSpace(string(p.BillingMode)))
}

func scaleFloatPointer(value *float64, rate float64) *float64 {
	if value == nil {
		return nil
	}
	scaled := *value * rate
	return &scaled
}

func nonNegativeFinite(value, fallback float64) float64 {
	if math.IsNaN(value) || math.IsInf(value, 0) || value < 0 {
		return fallback
	}
	return value
}

func groupFromPlazaGroup(group *PlazaGroup) *Group {
	if group == nil {
		return nil
	}
	return &Group{
		ID:                        group.ID,
		Platform:                  group.Platform,
		RateMultiplier:            group.RateMultiplier,
		PeakRateEnabled:           group.PeakRateEnabled,
		PeakStart:                 group.PeakStart,
		PeakEnd:                   group.PeakEnd,
		PeakRateMultiplier:        group.PeakRateMultiplier,
		ImageRateIndependent:      group.ImageRateIndependent,
		ImageRateMultiplier:       group.ImageRateMultiplier,
		VideoRateIndependent:      group.VideoRateIndependent,
		VideoRateMultiplier:       group.VideoRateMultiplier,
		LongContextPricingEnabled: group.LongContextPricingEnabled,
	}
}
