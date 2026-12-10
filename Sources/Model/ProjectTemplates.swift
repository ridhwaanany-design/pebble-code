import Foundation

struct TemplateError: Error { let message: String }

enum ProjectTemplate: String, CaseIterable, Identifiable {
    case cWatchface, cWithPhoneJS, alloy
    var id: String { rawValue }

    var title: String {
        switch self {
        case .cWatchface: "C Watchface"
        case .cWithPhoneJS: "C + PebbleKit JS"
        case .alloy: "Alloy (JavaScript)"
        }
    }

    var subtitle: String {
        switch self {
        case .cWatchface: "Native C watchface: time, date and battery. Full debugger support."
        case .cWithPhoneJS: "C on the watch with JavaScript on the phone, for weather, settings and web data."
        case .alloy: "Modern JavaScript running on the watch, powered by Moddable. For Pebble Time 2 and Round 2."
        }
    }

    var symbol: String {
        switch self {
        case .cWatchface: "c.square"
        case .cWithPhoneJS: "iphone.and.arrow.forward"
        case .alloy: "curlybraces.square"
        }
    }

    @MainActor
    func create(named name: String, in parent: URL) async -> Result<URL, TemplateError> {
        guard let pebble = Toolchain.shared.pebble else { return .failure(TemplateError(message: "The pebble tool isn't installed.")) }
        let slug = name.lowercased().replacingOccurrences(of: " ", with: "-")
            .filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        guard !slug.isEmpty else { return .failure(TemplateError(message: "Choose a name with letters or numbers.")) }
        let dir = parent.appendingPathComponent(slug)
        if FileManager.default.fileExists(atPath: dir.path) { return .failure(TemplateError(message: "\(dir.path) already exists.")) }
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        var args = ["new-project", slug]
        switch self {
        case .cWatchface: args.append("--c")
        case .cWithPhoneJS: args += ["--c", "--javascript"]
        case .alloy: args.append("--alloy")
        }
        let (status, output) = await ProcessRunner.run(pebble, args, cwd: parent)
        guard status == 0 else { return .failure(TemplateError(message: output)) }

        // Target Pebble Time 2 first: one platform keeps builds (and live reload) fast.
        let pkg = dir.appendingPathComponent("package.json")
        if let data = try? Data(contentsOf: pkg), var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           var pebbleCfg = json["pebble"] as? [String: Any] {
            pebbleCfg["displayName"] = name
            pebbleCfg["targetPlatforms"] = self == .alloy ? ["emery", "gabbro"] : ["emery"]
            pebbleCfg["watchapp"] = ["watchface": true]
            json["pebble"] = pebbleCfg
            if let out = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]) {
                try? out.write(to: pkg)
            }
        }
        if self != .alloy {
            let src = dir.appendingPathComponent("src/c/\(slug).c")
            try? Self.cSource.write(to: src, atomically: true, encoding: .utf8)
        }
        if self == .cWithPhoneJS {
            try? Self.phoneJS.write(to: dir.appendingPathComponent("src/pkjs/index.js"), atomically: true, encoding: .utf8)
        }
        return .success(dir)
    }

    static let cSource = """
    #include <pebble.h>

    static Window *s_window;
    static TextLayer *s_time_layer;
    static TextLayer *s_date_layer;
    static Layer *s_battery_layer;
    static int s_battery_level;

    static void update_time(void) {
      time_t now = time(NULL);
      struct tm *tick_time = localtime(&now);

      static char s_time[8];
      strftime(s_time, sizeof(s_time), clock_is_24h_style() ? "%H:%M" : "%I:%M", tick_time);
      text_layer_set_text(s_time_layer, s_time);

      static char s_date[16];
      strftime(s_date, sizeof(s_date), "%a %d %b", tick_time);
      text_layer_set_text(s_date_layer, s_date);
    }

    static void tick_handler(struct tm *tick_time, TimeUnits units_changed) {
      update_time();
    }

    static void battery_callback(BatteryChargeState state) {
      s_battery_level = state.charge_percent;
      layer_mark_dirty(s_battery_layer);
    }

    static void battery_update_proc(Layer *layer, GContext *ctx) {
      GRect bounds = layer_get_bounds(layer);
      int width = (s_battery_level * bounds.size.w) / 100;

      graphics_context_set_fill_color(ctx, GColorDarkGray);
      graphics_fill_rect(ctx, bounds, 2, GCornersAll);
      graphics_context_set_fill_color(ctx, s_battery_level > 20 ? GColorGreen : GColorRed);
      graphics_fill_rect(ctx, GRect(0, 0, width, bounds.size.h), 2, GCornersAll);
    }

    static void window_load(Window *window) {
      Layer *root = window_get_root_layer(window);
      GRect bounds = layer_get_bounds(root);

      s_time_layer = text_layer_create(GRect(0, bounds.size.h / 2 - 34, bounds.size.w, 50));
      text_layer_set_background_color(s_time_layer, GColorClear);
      text_layer_set_text_color(s_time_layer, GColorWhite);
      text_layer_set_font(s_time_layer, fonts_get_system_font(FONT_KEY_LECO_42_NUMBERS));
      text_layer_set_text_alignment(s_time_layer, GTextAlignmentCenter);
      layer_add_child(root, text_layer_get_layer(s_time_layer));

      s_date_layer = text_layer_create(GRect(0, bounds.size.h / 2 + 18, bounds.size.w, 30));
      text_layer_set_background_color(s_date_layer, GColorClear);
      text_layer_set_text_color(s_date_layer, GColorPictonBlue);
      text_layer_set_font(s_date_layer, fonts_get_system_font(FONT_KEY_GOTHIC_24_BOLD));
      text_layer_set_text_alignment(s_date_layer, GTextAlignmentCenter);
      layer_add_child(root, text_layer_get_layer(s_date_layer));

      s_battery_layer = layer_create(GRect(bounds.size.w / 2 - 30, 24, 60, 6));
      layer_set_update_proc(s_battery_layer, battery_update_proc);
      layer_add_child(root, s_battery_layer);
    }

    static void window_unload(Window *window) {
      text_layer_destroy(s_time_layer);
      text_layer_destroy(s_date_layer);
      layer_destroy(s_battery_layer);
    }

    static void init(void) {
      s_window = window_create();
      window_set_background_color(s_window, GColorBlack);
      window_set_window_handlers(s_window, (WindowHandlers) {
        .load = window_load,
        .unload = window_unload,
      });
      window_stack_push(s_window, true);

      update_time();
      tick_timer_service_subscribe(MINUTE_UNIT, tick_handler);

      battery_callback(battery_state_service_peek());
      battery_state_service_subscribe(battery_callback);
    }

    static void deinit(void) {
      tick_timer_service_unsubscribe();
      battery_state_service_unsubscribe();
      window_destroy(s_window);
    }

    int main(void) {
      init();
      APP_LOG(APP_LOG_LEVEL_DEBUG, "Watchface started");
      app_event_loop();
      deinit();
    }

    """

    static let phoneJS = """
    // PebbleKit JS runs on the phone. Use it for web requests, settings and location.

    Pebble.addEventListener('ready', function () {
      console.log('PebbleKit JS ready');
    });

    Pebble.addEventListener('appmessage', function (e) {
      console.log('Message from the watch: ' + JSON.stringify(e.payload));
    });

    """
}
