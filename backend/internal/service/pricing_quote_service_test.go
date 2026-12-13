//go:build unit

package service

import (
	"context"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestPricingQuoteService_ScalePricingAppliesEachAbsoluteFieldOnce(t *testing.T) {
	input := 1e-6
	output := 2e-6
	cache := 1e-7
	intervalInput := 3e-6
	pricing := &ChannelModelPricing{
		BillingMode:    BillingModeToken,
		Models:         []string{"gpt-quote"},
		InputPrice:     &input,
		OutputPrice:    &output,
		CacheReadPrice: &cache,
		Intervals: []PricingInterval{{
			MinTokens:   1000,
			InputPrice:  &intervalInput,
			OutputPrice: &output,
		}},
	}

	scaled := ScalePricing(pricing, 0.25)

	require.InDelta(t, 0.25e-6, *scaled.InputPrice, 1e-15)
	require.InDelta(t, 0.5e-6, *scaled.OutputPrice, 1e-15)
	require.InDelta(t, 0.025e-6, *scaled.CacheReadPrice, 1e-15)
	require.InDelta(t, 0.75e-6, *scaled.Intervals[0].InputPrice, 1e-15)
	require.InDelta(t, 0.5e-6, *scaled.Intervals[0].OutputPrice, 1e-15)

	// The source card must never be mutated because it can be a cached value.
	require.InDelta(t, 1e-6, *pricing.InputPrice, 1e-15)
	require.InDelta(t, 3e-6, *pricing.Intervals[0].InputPrice, 1e-15)
}

func TestPricingQuoteService_ApplyViewerRatesUsesUserAndIndependentMediaRates(t *testing.T) {
	tokenInput := 1e-6
	imageRequest := 0.02
	videoRequest := 0.1
	groups := []PlazaGroup{{
		ID:                   7,
		Name:                 "retail",
		Platform:             PlatformOpenAI,
		RateMultiplier:       0.25,
		ImageRateIndependent: true,
		ImageRateMultiplier:  0.2,
		VideoRateIndependent: true,
		VideoRateMultiplier:  0.4,
		Models: []PlazaModel{{
			Name:     "token-model",
			Platform: PlatformOpenAI,
			Pricing:  &ChannelModelPricing{BillingMode: BillingModeToken, InputPrice: &tokenInput},
		}, {
			Name:     "image-model",
			Platform: PlatformOpenAI,
			Pricing:  &ChannelModelPricing{BillingMode: BillingModeImage, PerRequestPrice: &imageRequest},
		}, {
			Name:     "video-model",
			Platform: PlatformOpenAI,
			Pricing:  &ChannelModelPricing{BillingMode: BillingModeVideo, PerRequestPrice: &videoRequest},
		}},
	}}
	userRate := 0.5
	service := NewPricingQuoteService(nil, nil)

	quoted := service.ApplyViewerRates(groups, map[int64]float64{7: userRate})

	require.InDelta(t, 0.5e-6, *quoted[0].Models[0].Pricing.InputPrice, 1e-15)
	require.InDelta(t, 0.004, *quoted[0].Models[1].Pricing.PerRequestPrice, 1e-15)
	require.InDelta(t, 0.04, *quoted[0].Models[2].Pricing.PerRequestPrice, 1e-15)
}

func TestReferencePricingResolver_BillingMatchesPublishedQuote(t *testing.T) {
	groupID := int64(7)
	inputPrice := 1e-6
	outputPrice := 2e-6
	billing := newTestBillingServiceWithPrices(map[string]*ModelPricing{
		"claude-sonnet-4": {
			InputPricePerToken:  inputPrice,
			OutputPricePerToken: outputPrice,
		},
	})
	legacyInput := 9e-6
	channel := newChannelServiceWithPricings(groupID, []ChannelModelPricing{{
		Models:      []string{"claude-sonnet-4"},
		BillingMode: BillingModeToken,
		InputPrice:  &legacyInput,
		OutputPrice: &legacyInput,
	}})
	resolver := NewReferencePricingResolver(channel, billing)
	group := &Group{
		ID:             groupID,
		Platform:       PlatformAnthropic,
		RateMultiplier: 0.25,
		ModelPricing: []ChannelModelPricing{{
			Models:      []string{"claude-sonnet-4"},
			BillingMode: BillingModeToken,
			InputPrice:  &legacyInput,
		}},
	}

	resolved := resolver.Resolve(context.Background(), PricingInput{
		Model:   "claude-sonnet-4",
		GroupID: &groupID,
		Group:   group,
	})
	require.Equal(t, PricingSourceLiteLLM, resolved.Source)
	require.NotNil(t, resolved.BasePricing)
	require.InDelta(t, inputPrice, resolved.BasePricing.InputPricePerToken, 1e-15)

	cost, err := billing.CalculateCostUnified(CostInput{
		Ctx:            context.Background(),
		Model:          "claude-sonnet-4",
		GroupID:        &groupID,
		Group:          group,
		Tokens:         UsageTokens{InputTokens: 1_000_000},
		RateMultiplier: group.RateMultiplier,
		Resolver:       resolver,
		Resolved:       resolved,
	})
	require.NoError(t, err)
	require.InDelta(t, 0.25, cost.ActualCost, 1e-12)

	baseInput := resolved.BasePricing.InputPricePerToken
	quoted := ScalePricing(&ChannelModelPricing{
		BillingMode: BillingModeToken,
		InputPrice:  &baseInput,
	}, group.RateMultiplier)
	require.InDelta(t, cost.ActualCost, *quoted.InputPrice*1_000_000, 1e-12)
}
