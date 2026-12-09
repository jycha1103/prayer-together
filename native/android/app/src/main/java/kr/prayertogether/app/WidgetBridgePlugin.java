package kr.prayertogether.app;

import android.appwidget.AppWidgetManager;
import android.content.ComponentName;
import android.content.Context;
import com.getcapacitor.JSObject;
import com.getcapacitor.Plugin;
import com.getcapacitor.PluginCall;
import com.getcapacitor.PluginMethod;
import com.getcapacitor.annotation.CapacitorPlugin;

// 앱 화면(웹)이 오늘 기도 시간, 기도 완료, 다음 알림, 최근 기도 제목을 여기로 보내면 위젯을 새로 그려요.
@CapacitorPlugin(name = "WidgetBridge")
public class WidgetBridgePlugin extends Plugin {
    @PluginMethod
    public void setData(PluginCall call) {
        Context ctx = getContext();
        JSObject d = call.getData();
        ctx.getSharedPreferences(PrayWidget.PREFS, Context.MODE_PRIVATE).edit().putString("data", d.toString()).apply();
        AppWidgetManager m = AppWidgetManager.getInstance(ctx);
        int[] ids = m.getAppWidgetIds(new ComponentName(ctx, PrayWidget.class));
        for (int id : ids) PrayWidget.draw(ctx, m, id);
        call.resolve();
    }
}
