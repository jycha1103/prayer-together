package kr.prayertogether.app;

import android.app.PendingIntent;
import android.appwidget.AppWidgetManager;
import android.appwidget.AppWidgetProvider;
import android.content.Context;
import android.content.Intent;
import android.net.Uri;
import android.view.View;
import android.widget.RemoteViews;
import org.json.JSONObject;

// 홈 화면 위젯: 오늘 기도 시간, 기도 완료, 다음 기도 알림, 최근 기도 제목
// "+5분"과 "기도 완료"를 누르면 앱이 열리면서 바로 기록돼요.
public class PrayWidget extends AppWidgetProvider {
    static final String PREFS = "pt_widget";

    @Override
    public void onUpdate(Context ctx, AppWidgetManager m, int[] ids) {
        for (int id : ids) draw(ctx, m, id);
    }

    static PendingIntent open(Context ctx, String url, int code) {
        Intent i = new Intent(Intent.ACTION_VIEW, Uri.parse(url), ctx, MainActivity.class);
        i.setFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_SINGLE_TOP);
        return PendingIntent.getActivity(ctx, code, i, PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
    }

    static void draw(Context ctx, AppWidgetManager m, int id) {
        RemoteViews v = new RemoteViews(ctx.getPackageName(), R.layout.widget_pray);
        JSONObject d;
        try { d = new JSONObject(ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString("data", "{}")); }
        catch (Exception e) { d = new JSONObject(); }
        String today = new java.text.SimpleDateFormat("yyyy-MM-dd", java.util.Locale.KOREA).format(new java.util.Date());
        boolean fresh = today.equals(d.optString("day", ""));
        int mins = fresh ? d.optInt("mins", 0) : 0;
        boolean done = fresh && d.optBoolean("done", false);
        String next = d.optString("next", "");
        String item = d.optString("item", "");
        v.setTextViewText(R.id.w_mins, String.valueOf(mins));
        v.setTextViewText(R.id.w_done, done ? "✓ 오늘 기도 완료" : "아직 기도 전");
        v.setInt(R.id.w_done, "setBackgroundResource", done ? R.drawable.widget_pill_on : R.drawable.widget_pill);
        v.setTextViewText(R.id.w_next, next.isEmpty() ? "" : "🔔 " + next);
        v.setViewVisibility(R.id.w_next, next.isEmpty() ? View.GONE : View.VISIBLE);
        v.setTextViewText(R.id.w_item, item);
        v.setViewVisibility(R.id.w_item_box, item.isEmpty() ? View.GONE : View.VISIBLE);
        v.setOnClickPendingIntent(R.id.w_root, open(ctx, "kr.prayertogether.app://open", 1));
        v.setOnClickPendingIntent(R.id.w_add, open(ctx, "kr.prayertogether.app://add?m=5", 2));
        v.setOnClickPendingIntent(R.id.w_done, open(ctx, "kr.prayertogether.app://attend", 3));
        m.updateAppWidget(id, v);
    }
}
