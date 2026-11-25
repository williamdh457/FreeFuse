#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define FF_DOVI_MAX_CURVES 3
#define FF_DOVI_MAX_PIVOTS 9
#define FF_DOVI_MAX_PIECES 8
#define FF_DOVI_MAX_L2 32
#define FF_DOVI_MAX_L8 32
#define FF_DOVI_MAX_L10 16

typedef struct Context FF_DoviContext;

typedef struct {
    uint8_t num_pivots;
    uint16_t pivots[FF_DOVI_MAX_PIVOTS];
    uint8_t mapping_idc;
    int64_t poly_coef_int[FF_DOVI_MAX_PIECES][3];
    uint64_t poly_coef[FF_DOVI_MAX_PIECES][3];
    uint8_t mmr_order_minus1[FF_DOVI_MAX_PIECES];
    int64_t mmr_constant_int[FF_DOVI_MAX_PIECES];
    uint64_t mmr_constant[FF_DOVI_MAX_PIECES];
    int64_t mmr_coef_int[FF_DOVI_MAX_PIECES][3][7];
    uint64_t mmr_coef[FF_DOVI_MAX_PIECES][3][7];
} FF_DoviCurve;

typedef struct {
    uint16_t target_max_pq;
    uint16_t trim_slope;
    uint16_t trim_offset;
    uint16_t trim_power;
    uint16_t trim_chroma_weight;
    uint16_t trim_saturation_gain;
    int16_t ms_weight;
} FF_DoviLevel2;

typedef struct {
    uint8_t target_display_index;
    uint16_t trim_slope;
    uint16_t trim_offset;
    uint16_t trim_power;
    uint16_t trim_chroma_weight;
    uint16_t trim_saturation_gain;
    uint16_t ms_weight;
    uint16_t target_mid_contrast;
    uint16_t clip_trim;
} FF_DoviLevel8;

typedef struct {
    uint8_t target_display_index;
    uint16_t target_max_pq;
    uint16_t target_min_pq;
    uint8_t target_primary_index;
} FF_DoviLevel10;

typedef struct {
    uint8_t coefficient_data_type;
    uint64_t coefficient_log2_denom;
    uint8_t bl_bit_depth_minus8;
    uint8_t el_bit_depth_minus8;
    bool disable_residual_flag;

    uint64_t mapping_color_space;
    FF_DoviCurve curves[FF_DOVI_MAX_CURVES];

    bool has_nlq;
    int32_t nlq_method_idc;
    uint16_t nlq_offset[3];
    uint64_t vdr_in_max_int[3];
    uint64_t vdr_in_max[3];
    uint64_t linear_deadzone_slope_int[3];
    uint64_t linear_deadzone_slope[3];
    uint64_t linear_deadzone_threshold_int[3];
    uint64_t linear_deadzone_threshold[3];

    int16_t ycc_to_rgb_coef[9];
    uint32_t ycc_to_rgb_offset[3];
    int16_t rgb_to_lms_coef[9];
    uint16_t source_min_pq;
    uint16_t source_max_pq;

    bool has_l1;
    uint16_t l1_min_pq;
    uint16_t l1_max_pq;
    uint16_t l1_avg_pq;

    uint16_t l2_count;
    FF_DoviLevel2 l2[FF_DOVI_MAX_L2];
    uint16_t l8_count;
    FF_DoviLevel8 l8[FF_DOVI_MAX_L8];
    uint16_t l10_count;
    FF_DoviLevel10 l10[FF_DOVI_MAX_L10];
} FF_DoviParsedRpu;

FF_DoviContext *ff_dovi_create(void);
void ff_dovi_destroy(FF_DoviContext *ctx);
int32_t ff_dovi_parse_raw(FF_DoviContext *ctx, const uint8_t *data, size_t count,
                          FF_DoviParsedRpu *out, char *err_buf, size_t err_buf_len);
char *ff_dovi_parse(FF_DoviContext *ctx, const uint8_t *data, size_t count);
void ff_dovi_free(char *text);
