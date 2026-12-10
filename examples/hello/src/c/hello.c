#include <pebble.h>

// A minimal digital watchface: the time, large, with the date under it.
// Change anything below and Pebble Code's live preview updates the watch as you type.

static Window *s_window;
static TextLayer *s_time_layer;
static TextLayer *s_date_layer;

static void update_time(struct tm *now) {
  static char time_text[8];
  static char date_text[16];
  strftime(time_text, sizeof(time_text), clock_is_24h_style() ? "%H:%M" : "%I:%M", now);
  strftime(date_text, sizeof(date_text), "%a %d %b", now);
  text_layer_set_text(s_time_layer, time_text);
  text_layer_set_text(s_date_layer, date_text);
}

static void tick_handler(struct tm *now, TimeUnits units_changed) {
  update_time(now);
}

static TextLayer *make_label(GRect frame, const char *font, GColor color) {
  TextLayer *layer = text_layer_create(frame);
  text_layer_set_background_color(layer, GColorClear);
  text_layer_set_text_color(layer, color);
  text_layer_set_font(layer, fonts_get_system_font(font));
  text_layer_set_text_alignment(layer, GTextAlignmentCenter);
  return layer;
}

static void window_load(Window *window) {
  Layer *root = window_get_root_layer(window);
  GRect bounds = layer_get_bounds(root);
  int mid = bounds.size.h / 2;

  s_time_layer = make_label(GRect(0, mid - 34, bounds.size.w, 50), FONT_KEY_LECO_42_NUMBERS, GColorWhite);
  s_date_layer = make_label(GRect(0, mid + 18, bounds.size.w, 24), FONT_KEY_GOTHIC_18_BOLD,
                            PBL_IF_COLOR_ELSE(GColorChromeYellow, GColorWhite));
  layer_add_child(root, text_layer_get_layer(s_time_layer));
  layer_add_child(root, text_layer_get_layer(s_date_layer));

  time_t t = time(NULL);
  update_time(localtime(&t));
}

static void window_unload(Window *window) {
  text_layer_destroy(s_time_layer);
  text_layer_destroy(s_date_layer);
}

int main(void) {
  s_window = window_create();
  window_set_background_color(s_window, GColorBlack);
  window_set_window_handlers(s_window, (WindowHandlers) {
    .load = window_load,
    .unload = window_unload,
  });
  window_stack_push(s_window, true);
  tick_timer_service_subscribe(MINUTE_UNIT, tick_handler);
  app_event_loop();
  tick_timer_service_unsubscribe();
  window_destroy(s_window);
}
