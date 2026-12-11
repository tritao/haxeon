// ABI layout checks, the API version, and the handle tables every C API unit shares.

#include "api_internal.h"

#include "prepare/prepared_path.h"

static_assert(sizeof(nkui_command_header) == sizeof(nkui::CommandHeader));
static_assert(sizeof(nkui_draw_rect_border_command) == sizeof(nkui::DrawRectBorderCommand));
static_assert(sizeof(nkui_text_metrics) == 5 * sizeof(uint32_t));
static_assert(sizeof(nkui_text_position) == 2 * sizeof(uint32_t));
static_assert(sizeof(nkui_text_caret) == 7 * sizeof(uint32_t));
static_assert(sizeof(nkui_text_rect) == 5 * sizeof(uint32_t));
static_assert(sizeof(nkui_text_style) == 4 * sizeof(uint32_t));
static_assert(sizeof(nkui_paragraph_style) == 6 * sizeof(uint32_t));
static_assert(sizeof(nkui_layout_frame_input) == 4 * sizeof(uint32_t));
static_assert(sizeof(nkui_path_element) == 7 * sizeof(uint32_t));
static_assert(sizeof(nkui_color) == 4 * sizeof(uint32_t));
static_assert(sizeof(nkui_gradient_stop) == 5 * sizeof(uint32_t));
static_assert(nkui::kMaxPreparedGradientStops == NKUI_GRADIENT_MAX_STOPS);
static_assert(sizeof(nkui_transform_command) == sizeof(nkui::SetTransformCommand));
static_assert(sizeof(nkui_resource_command) == sizeof(nkui::DrawResourceCommand));
static_assert(sizeof(nkui_scalar_command) == sizeof(nkui::SetGlobalAlphaCommand));
static_assert(sizeof(nkui_composite_command) == sizeof(nkui::SetCompositeModeCommand));
static_assert(sizeof(nkui_rect_command) == sizeof(nkui::ClipRectCommand));
static_assert(sizeof(nkui_draw_rect_command) == sizeof(nkui::DrawRectResourceCommand));
static_assert(sizeof(nkui_layer_command) == sizeof(nkui::BeginLayerCommand));
static_assert(sizeof(nkui_layer_v1_unbounded_command) ==
              sizeof(nkui::BeginLayerUnboundedV1Command));
static_assert(sizeof(nkui_layer_v1_command) == sizeof(nkui::BeginLayerV1Command));
static_assert(sizeof(nkui_layer_v1_effect_command) == sizeof(nkui::BeginLayerEffectV1Command));
static_assert(sizeof(nkui_layer_v1_mask_command) == sizeof(nkui::BeginLayerMaskV1Command));
static_assert(sizeof(nkui_layer_v1_backdrop_command) == sizeof(nkui::BeginLayerBackdropV1Command));
static_assert(sizeof(nkui_layer_v1_custom_effect_command) ==
              sizeof(nkui::BeginLayerCustomEffectV1Command));
static_assert(sizeof(nkui_custom_effect_descriptor) == sizeof(nkui::CustomEffectDescriptor));
static_assert(sizeof(nkui_effect_op_command) == sizeof(nkui::EffectOpCommand));
static_assert(sizeof(nkui_stroke_path_command) == sizeof(nkui::StrokePathCommand));

namespace nkui_api {

// The handle tables are never destroyed. A program may exit with handles still live, and their teardown then would
// call into NativeKit GPU after its own statics are gone; the operating system reclaims everything at exit anyway.
std::mutex lists_mutex;
std::vector<DisplayListSlot> &lists = *new std::vector<DisplayListSlot>();
std::mutex resources_mutex;
std::vector<ResourceSlot> &resources = *new std::vector<ResourceSlot>();
std::mutex renderers_mutex;
std::deque<RendererSlot> &renderers = *new std::deque<RendererSlot>();
std::mutex layout_sessions_mutex;
std::vector<LayoutSessionSlot> &layout_sessions = *new std::vector<LayoutSessionSlot>();
std::shared_mutex renderer_execution_mutex;
std::mutex renderer_cpu_mutex;

} // namespace nkui_api

extern "C" uint32_t nkui_api_version(void) {
    return NKUI_API_VERSION;
}
