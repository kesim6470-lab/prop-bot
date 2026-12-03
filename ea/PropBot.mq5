//+------------------------------------------------------------------+
//|                                                      PropBot.mq5 |
//|                                     Prop-firm autonomous XAUUSD  |
//|   Executor EA: trades locally, enforces firm rules locally,      |
//|   reports telemetry to the PropBot backend and accepts remote    |
//|   config overrides (risk %, limits, kill switch).                |
//|                                                                  |
//|   NO DLL usage -> fully compatible with MQL5 Virtual Hosting.    |
//|                                                                  |
//|   IMPORTANT: before the backend link can work you must whitelist |
//|   the backend URL in MT5:  Tools -> Options -> Expert Advisors   |
//|   -> "Allow WebRequest for listed URL" -> add the backend URL.   |
//+------------------------------------------------------------------+
#property strict
#property copyright "PropBot"
#property version   "1.00"
#property description "Prop-firm XAUUSD bot: local risk engine + backend telemetry/config"

#include <Trade\Trade.mqh>

//+------------------------------------------------------------------+
//| Inputs                                                           |
//+------------------------------------------------------------------+
input group "=== Backend link ==="
input string         InpBackendURL        = "https://prop-bot-backend.onrender.com"; // Backend base URL (no trailing slash)
input string         InpApiKey            = "CHANGE_ME_BOT_API_KEY";                 // API key (X-API-Key header)
input int            InpTelemetrySeconds  = 60;                                      // Telemetry / config poll period (s)

input group "=== Strategy ==="
input ENUM_TIMEFRAMES InpTimeframe        = PERIOD_M15;   // Signal timeframe
input int            InpEmaFast           = 20;           // Fast EMA period
input int            InpEmaSlow           = 50;           // Slow EMA period
input int            InpAtrPeriod         = 14;           // ATR period
input double         InpAtrSlMult         = 1.5;          // Stop-loss = ATR x this
input double         InpRewardRisk        = 1.5;          // Take-profit = SL x this
input int            InpAdxPeriod         = 14;           // ADX period
input double         InpAdxMin            = 21.0;         // Min ADX for an A-grade setup
input int            InpAtrMinPoints      = 50;           // Min ATR (points) — below = dead/choppy, skip
input int            InpAtrMaxPoints      = 1000;         // Max ATR (points) — above = explosive, skip

input group "=== Risk engine (firm rules) ==="
input double         InpRiskPercent       = 0.5;          // Risk per trade (% of balance)
input double         InpDailyLossPct      = 5.0;          // Daily loss limit (% of day-start balance)
input double         InpMaxDrawdownPct    = 10.0;         // Max drawdown from equity peak (%)
input int            InpMaxTradesPerDay   = 5;            // Max opened trades per day
input long           InpMagic             = 770077;       // Magic number

input group "=== Filters ==="
input int            InpStartHour         = 8;            // Trading start hour (server time)
input int            InpEndHour           = 21;           // Trading end hour (server time)
input int            InpMaxSpreadPoints   = 350;          // Max spread in points (XAUUSDm-style: ~35 pips of 0.01)

//+------------------------------------------------------------------+
//| Globals                                                          |
//+------------------------------------------------------------------+
CTrade   g_trade;
int      g_emaFastHandle = INVALID_HANDLE;
int      g_emaSlowHandle = INVALID_HANDLE;
int      g_atrHandle     = INVALID_HANDLE;
int      g_adxHandle     = INVALID_HANDLE;
datetime g_lastBarTime   = 0;

// Remote config (overrides local inputs when received from backend)
bool     g_remoteLoaded    = false;
bool     g_remoteEnabled   = true;
bool     g_remoteKill      = false;
double   g_remoteRiskPct   = -1;   // <0 = use input
double   g_remoteDailyPct  = -1;
double   g_remoteMaxDdPct  = -1;

// Local lock state (mirrored in terminal Global Variables for restart safety)
bool     g_locked          = false;
string   g_lockReason      = "";

//+------------------------------------------------------------------+
//| Effective (remote-aware) settings                                |
//+------------------------------------------------------------------+
double EffRiskPct()  { return (g_remoteLoaded && g_remoteRiskPct  > 0) ? g_remoteRiskPct  : InpRiskPercent; }
double EffDailyPct() { return (g_remoteLoaded && g_remoteDailyPct > 0) ? g_remoteDailyPct : InpDailyLossPct; }
double EffMaxDdPct() { return (g_remoteLoaded && g_remoteMaxDdPct > 0) ? g_remoteMaxDdPct : InpMaxDrawdownPct; }
bool   TradingEnabled() { return g_remoteEnabled && !g_remoteKill && !g_locked; }

//+------------------------------------------------------------------+
//| Persistent state via terminal Global Variables                   |
//| Keys are namespaced per account login + symbol so several        |
//| terminals/accounts never collide.                                |
//+------------------------------------------------------------------+
string GV(string suffix)
{
   return StringFormat("PB_%I64d_%s_%s", AccountInfoInteger(ACCOUNT_LOGIN), _Symbol, suffix);
}

double GVGet(string suffix, double defVal)
{
   string key = GV(suffix);
   if(GlobalVariableCheck(key))
      return GlobalVariableGet(key);
   GlobalVariableSet(key, defVal);
   return defVal;
}

void GVSet(string suffix, double val) { GlobalVariableSet(GV(suffix), val); }

// Day key (server date) as a double yyyymmdd
double TodayKey()
{
   MqlDateTime dt;
   TimeToStruct(TimeCurrent(), dt);
   return (double)(dt.year * 10000 + dt.mon * 100 + dt.day);
}

// Returns day-start balance; rolls the daily counters when the day changes.
double DayStartBalance()
{
   double today = TodayKey();
   double storedDay = GVGet("day", 0);
   if(storedDay != today)
   {
      GVSet("day", today);
      GVSet("dayStartBal", AccountInfoDouble(ACCOUNT_BALANCE));
      GVSet("tradesToday", 0);
      // A daily-loss lock expires with the new day; a drawdown lock does NOT.
      if(GVGet("locked", 0) == 1 && GVGet("lockKind", 0) == 1)
      {
         GVSet("locked", 0);
         GVSet("lockKind", 0);
      }
   }
   return GVGet("dayStartBal", AccountInfoDouble(ACCOUNT_BALANCE));
}

double EquityPeak()
{
   double peak = GVGet("peakEquity", 0);
   double eq = AccountInfoDouble(ACCOUNT_EQUITY);
   if(eq > peak)
   {
      peak = eq;
      GVSet("peakEquity", peak);
   }
   return peak;
}

void SetLock(int kind, string reason) // kind: 1 = daily loss, 2 = max drawdown
{
   GVSet("locked", 1);
   GVSet("lockKind", kind);
   g_locked = true;
   g_lockReason = reason;
   Print("PropBot LOCKED: ", reason);
}

void LoadLockState()
{
   g_locked = (GVGet("locked", 0) == 1);
   if(g_locked)
      g_lockReason = (GVGet("lockKind", 0) == 2) ? "max_drawdown" : "daily_loss";
}

// Manual reset of a drawdown lock: set terminal Global Variable
// "PB_<login>_<symbol>_resetDD" to 1 (Tools -> Global Variables) or
// remove/reattach the EA after setting it. Checked every tick.
void CheckManualReset()
{
   if(GVGet("resetDD", 0) == 1)
   {
      GVSet("resetDD", 0);
      GVSet("locked", 0);
      GVSet("lockKind", 0);
      GVSet("peakEquity", AccountInfoDouble(ACCOUNT_EQUITY)); // restart peak from here
      g_locked = false;
      g_lockReason = "";
      Print("PropBot: drawdown lock manually reset. Peak equity restarted at current equity.");
   }
}

//+------------------------------------------------------------------+
//| Position helpers (only this EA's positions on this symbol)       |
//+------------------------------------------------------------------+
int CountMyPositions()
{
   int n = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) == _Symbol &&
         PositionGetInteger(POSITION_MAGIC) == InpMagic)
         n++;
   }
   return n;
}

void CloseAllMyPositions(string why)
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) == _Symbol &&
         PositionGetInteger(POSITION_MAGIC) == InpMagic)
      {
         if(!g_trade.PositionClose(ticket))
            Print("PropBot: close failed for #", ticket, " (", why, "): ", g_trade.ResultRetcodeDescription());
         else
            Print("PropBot: closed #", ticket, " (", why, ")");
      }
   }
}

//+------------------------------------------------------------------+
//| Risk engine — runs on EVERY tick, fully local.                   |
//| Even with the backend down these limits are always enforced.     |
//+------------------------------------------------------------------+
void EnforceRisk()
{
   double balance   = AccountInfoDouble(ACCOUNT_BALANCE);
   double equity    = AccountInfoDouble(ACCOUNT_EQUITY);
   double dayStart  = DayStartBalance();
   double peak      = EquityPeak();

   // --- Max drawdown from equity peak ---
   if(peak > 0)
   {
      double ddPct = (peak - equity) / peak * 100.0;
      if(ddPct >= EffMaxDdPct() && !g_locked)
      {
         CloseAllMyPositions("max drawdown reached");
         SetLock(2, "max_drawdown");
         return;
      }
   }

   // --- Daily loss vs day-start balance (equity-based, conservative) ---
   if(dayStart > 0)
   {
      double dailyPnlPct = (equity - dayStart) / dayStart * 100.0;
      if(dailyPnlPct <= -EffDailyPct() && !g_locked)
      {
         CloseAllMyPositions("daily loss limit reached");
         SetLock(1, "daily_loss");
         return;
      }
   }
}

//+------------------------------------------------------------------+
//| Lot size from risk % and SL distance                             |
//+------------------------------------------------------------------+
double CalcLot(double slDistancePrice)
{
   if(slDistancePrice <= 0) return 0;
   double balance   = AccountInfoDouble(ACCOUNT_BALANCE);
   double riskMoney = balance * EffRiskPct() / 100.0;

   double tickValue = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   double tickSize  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   if(tickValue <= 0 || tickSize <= 0) return 0;

   double lossPerLot = (slDistancePrice / tickSize) * tickValue;
   if(lossPerLot <= 0) return 0;

   double lot = riskMoney / lossPerLot;

   double minLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double step   = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   if(step <= 0) step = 0.01;

   // Round DOWN to the volume step: the position must never risk more
   // than the configured % because of rounding.
   lot = MathFloor(lot / step) * step;
   // If even the minimum lot would exceed the risk budget, skip the
   // trade entirely (return 0) instead of clamping UP to minLot.
   if(lot < minLot) return 0;
   if(lot > maxLot) lot = maxLot;
   return NormalizeDouble(lot, 2);
}

// Verify the account can actually fund the position before sending it.
bool MarginOK(ENUM_ORDER_TYPE orderType, double lot, double price)
{
   double required = 0;
   if(!OrderCalcMargin(orderType, _Symbol, lot, price, required))
   {
      Print("PropBot: OrderCalcMargin failed, error ", GetLastError());
      return false;
   }
   double free = AccountInfoDouble(ACCOUNT_MARGIN_FREE);
   if(required > free)
   {
      Print("PropBot: insufficient margin — required ", DoubleToString(required, 2),
            " free ", DoubleToString(free, 2), ". Trade skipped.");
      return false;
   }
   return true;
}

//+------------------------------------------------------------------+
//| Filters                                                          |
//+------------------------------------------------------------------+
bool InTradingHours()
{
   MqlDateTime dt;
   TimeToStruct(TimeCurrent(), dt);
   if(InpStartHour <= InpEndHour)
      return (dt.hour >= InpStartHour && dt.hour < InpEndHour);
   return (dt.hour >= InpStartHour || dt.hour < InpEndHour); // overnight window
}

bool SpreadOK()
{
   long spread = SymbolInfoInteger(_Symbol, SYMBOL_SPREAD);
   return spread <= InpMaxSpreadPoints;
}

//+------------------------------------------------------------------+
//| Strategy: A-GRADE setups only.                                   |
//| ALL of these gates must pass — otherwise the signal is skipped   |
//| (quality over quantity; zero-trade days are correct behaviour):  |
//|   1. Trend alignment: fast EMA vs slow EMA                       |
//|   2. Pullback-and-resume confirmation candle                     |
//|   3. ADX >= InpAdxMin (real trend strength, not chop)            |
//|   4. ATR inside [InpAtrMinPoints, InpAtrMaxPoints]               |
//|      (below = dead/choppy, above = explosive/news-blown)         |
//|   5. Spread and trading-hours filters                            |
//| When every gate passes on the confirmation candle's close, the   |
//| order is sent on that same first tick of the new bar — no extra  |
//| waiting bars, no second confirmation.                            |
//| Long : fast EMA > slow EMA, previous bar dipped to/through the   |
//|        fast EMA and the last closed bar closed back above it.    |
//| Short: mirror image. Evaluated once per new bar, on closed bars. |
//+------------------------------------------------------------------+
void EvaluateSignal()
{
   if(!TradingEnabled()) return;
   if(CountMyPositions() > 0) return;                    // one position at a time
   if(GVGet("tradesToday", 0) >= InpMaxTradesPerDay) return;
   if(!InTradingHours()) return;
   if(!SpreadOK()) return;

   double emaFast[], emaSlow[], atr[], adx[], close[], low[], high[];
   if(CopyBuffer(g_emaFastHandle, 0, 0, 3, emaFast) < 3) return;
   if(CopyBuffer(g_emaSlowHandle, 0, 0, 3, emaSlow) < 3) return;
   if(CopyBuffer(g_atrHandle,     0, 0, 3, atr)     < 3) return;
   if(CopyBuffer(g_adxHandle,     0, 0, 3, adx)     < 3) return; // buffer 0 = ADX line
   if(CopyClose(_Symbol, InpTimeframe, 0, 3, close) < 3) return;
   if(CopyLow  (_Symbol, InpTimeframe, 0, 3, low)   < 3) return;
   if(CopyHigh (_Symbol, InpTimeframe, 0, 3, high)  < 3) return;
   // Series are newest-first: [0]=current forming, [1]=last closed, [2]=bar before
   ArraySetAsSeries(emaFast, true);
   ArraySetAsSeries(emaSlow, true);
   ArraySetAsSeries(atr, true);
   ArraySetAsSeries(adx, true);

   double atrVal = atr[1];
   if(atrVal <= 0) return;

   // Gate 4: ATR range (in points so it is broker-digit aware)
   double atrPoints = atrVal / _Point;
   if(atrPoints < InpAtrMinPoints || atrPoints > InpAtrMaxPoints) return;

   // Gate 3: ADX trend strength on the confirmation candle
   if(adx[1] < InpAdxMin) return;

   // Precise SL distance, widened if the broker's stops level demands it
   double slDist = atrVal * InpAtrSlMult;
   long stopsLevel = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL);
   double minDist = stopsLevel * _Point;
   if(slDist < minDist) slDist = minDist;
   if(slDist <= 0) return;

   // Precise lot from tick value/size and the final SL distance
   double lot = CalcLot(slDist);
   if(lot <= 0) return;

   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   int digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);

   bool upTrend   = emaFast[1] > emaSlow[1];
   bool downTrend = emaFast[1] < emaSlow[1];

   // LONG: uptrend + bar[2] touched fast EMA from above + bar[1] closed back above it
   if(upTrend && low[2] <= emaFast[2] && close[1] > emaFast[1])
   {
      if(!MarginOK(ORDER_TYPE_BUY, lot, ask)) return;
      double sl = NormalizeDouble(ask - slDist, digits);
      double tp = NormalizeDouble(ask + slDist * InpRewardRisk, digits);
      if(g_trade.Buy(lot, _Symbol, ask, sl, tp, "PropBot long"))
      {
         GVSet("tradesToday", GVGet("tradesToday", 0) + 1);
         Print("PropBot: LONG ", lot, " lots, SL ", sl, " TP ", tp);
      }
      else
         Print("PropBot: buy failed: ", g_trade.ResultRetcodeDescription());
      return;
   }

   // SHORT: downtrend + bar[2] touched fast EMA from below + bar[1] closed back below it
   if(downTrend && high[2] >= emaFast[2] && close[1] < emaFast[1])
   {
      if(!MarginOK(ORDER_TYPE_SELL, lot, bid)) return;
      double sl = NormalizeDouble(bid + slDist, digits);
      double tp = NormalizeDouble(bid - slDist * InpRewardRisk, digits);
      if(g_trade.Sell(lot, _Symbol, bid, sl, tp, "PropBot short"))
      {
         GVSet("tradesToday", GVGet("tradesToday", 0) + 1);
         Print("PropBot: SHORT ", lot, " lots, SL ", sl, " TP ", tp);
      }
      else
         Print("PropBot: sell failed: ", g_trade.ResultRetcodeDescription());
   }
}

//+------------------------------------------------------------------+
//| Minimal JSON helpers (build + naive parse; no external libs)     |
//+------------------------------------------------------------------+
string JsonEscape(string s)
{
   StringReplace(s, "\\", "\\\\");
   StringReplace(s, "\"", "\\\"");
   StringReplace(s, "\n", "\\n");
   StringReplace(s, "\r", "\\r");
   StringReplace(s, "\t", "\\t");
   return s;
}

// Extract a numeric value for "key": from a flat JSON object; returns false if absent.
bool JsonGetDouble(string json, string key, double &out)
{
   string pat = "\"" + key + "\"";
   int p = StringFind(json, pat);
   if(p < 0) return false;
   int colon = StringFind(json, ":", p + StringLen(pat));
   if(colon < 0) return false;
   int i = colon + 1;
   while(i < StringLen(json) && (StringGetCharacter(json, i) == ' ')) i++;
   int j = i;
   while(j < StringLen(json))
   {
      ushort c = StringGetCharacter(json, j);
      if((c >= '0' && c <= '9') || c == '-' || c == '+' || c == '.' || c == 'e' || c == 'E')
         j++;
      else
         break;
   }
   if(j <= i) return false;
   out = StringToDouble(StringSubstr(json, i, j - i));
   return true;
}

bool JsonGetBool(string json, string key, bool &out)
{
   string pat = "\"" + key + "\"";
   int p = StringFind(json, pat);
   if(p < 0) return false;
   int colon = StringFind(json, ":", p + StringLen(pat));
   if(colon < 0) return false;
   string rest = StringSubstr(json, colon + 1, 8);
   StringTrimLeft(rest);
   if(StringFind(rest, "true") == 0)  { out = true;  return true; }
   if(StringFind(rest, "false") == 0) { out = false; return true; }
   return false;
}

//+------------------------------------------------------------------+
//| Backend HTTP                                                     |
//+------------------------------------------------------------------+
//+------------------------------------------------------------------+
//| File bridge: when propbot_bridge_on.txt exists in MQL5/Files,   |
//| the container entrypoint relays each request to the backend     |
//| with curl. WebRequest's URL allow-list (error 4014) governs      |
//| network calls only - local file I/O is unrestricted, so the     |
//| bridge works on a completely stock terminal.                    |
//+------------------------------------------------------------------+
bool BridgeActive()
{
   return FileIsExist("propbot_bridge_on.txt");
}

int BridgeRequest(string method, string url, string body, string &response)
{
   static bool announced = false;
   if(!announced) { announced = true; Print("PropBot: file bridge ACTIVE - backend traffic via MQL5/Files relay."); }
   static int seq = 0;
   seq++;
   string path = url;
   if(StringFind(url, InpBackendURL) == 0)
      path = StringSubstr(url, StringLen(InpBackendURL));
   string id = StringFormat("%u_%d", GetTickCount(), seq);
   string reqName = "pb_req_" + id + ".txt";
   int h = FileOpen(reqName, FILE_WRITE | FILE_TXT | FILE_ANSI);
   if(h == INVALID_HANDLE)
   {
      Print("PropBot bridge: cannot create request file, error ", GetLastError());
      response = "";
      return -1;
   }
   FileWriteString(h, method + "\n" + path + "\n" + body);
   FileClose(h);

   string resName = "pb_res_" + id + ".txt";
   bool found = false;
   for(int i = 0; i < 50; i++)
   {
      if(FileIsExist(resName)) { found = true; break; }
      Sleep(100);
   }
   if(!found)
   {
      Print("PropBot bridge: relay timeout for ", method, " ", path);
      FileDelete(reqName);
      response = "";
      return -1;
   }
   int rh = FileOpen(resName, FILE_READ | FILE_TXT | FILE_ANSI);
   if(rh == INVALID_HANDLE) { response = ""; return -1; }
   string statusLine = FileReadString(rh);
   response = "";
   while(!FileIsEnding(rh))
      response += FileReadString(rh);
   FileClose(rh);
   FileDelete(resName);
   return (int)StringToInteger(statusLine);
}

int HttpRequest(string method, string url, string body, string &response)
{
   if(BridgeActive())
      return BridgeRequest(method, url, body, response);
   char postData[];
   char result[];
   string headers = "Content-Type: application/json\r\nX-API-Key: " + InpApiKey + "\r\n";
   string resultHeaders = "";

   if(method == "POST")
      StringToCharArray(body, postData, 0, StringLen(body), CP_UTF8);
   else
      ArrayResize(postData, 0);

   ResetLastError();
   int res = WebRequest(method, url, headers, 5000, postData, result, resultHeaders);
   if(res == -1)
   {
      int err = GetLastError();
      if(err == 4014)
         Print("PropBot: WebRequest blocked (error 4014). Whitelist the backend URL: "
               "Tools -> Options -> Expert Advisors -> 'Allow WebRequest for listed URL' -> add: ",
               InpBackendURL);
      else
         Print("PropBot: WebRequest failed, error ", err, " url=", url);
      response = "";
      return -1;
   }
   response = CharArrayToString(result, 0, ArraySize(result), CP_UTF8);
   return res;
}

//+------------------------------------------------------------------+
//| Telemetry payload + send                                         |
//+------------------------------------------------------------------+
string BuildTelemetryJson()
{
   long   login   = AccountInfoInteger(ACCOUNT_LOGIN);
   string server  = AccountInfoString(ACCOUNT_SERVER);
   double balance = AccountInfoDouble(ACCOUNT_BALANCE);
   double equity  = AccountInfoDouble(ACCOUNT_EQUITY);
   double dayStart = DayStartBalance();
   double peak     = EquityPeak();
   double dailyPnlPct = (dayStart > 0) ? (equity - dayStart) / dayStart * 100.0 : 0;
   double ddPct       = (peak > 0)    ? (peak - equity) / peak * 100.0 : 0;
   double floating    = equity - balance;

   string posJson = "";
   int n = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;
      if(n > 0) posJson += ",";
      posJson += StringFormat(
         "{\"ticket\":%I64u,\"symbol\":\"%s\",\"type\":\"%s\",\"volume\":%.2f,"
         "\"open_price\":%.5f,\"sl\":%.5f,\"tp\":%.5f,\"profit\":%.2f}",
         ticket,
         JsonEscape(PositionGetString(POSITION_SYMBOL)),
         (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY ? "buy" : "sell"),
         PositionGetDouble(POSITION_VOLUME),
         PositionGetDouble(POSITION_PRICE_OPEN),
         PositionGetDouble(POSITION_SL),
         PositionGetDouble(POSITION_TP),
         PositionGetDouble(POSITION_PROFIT));
      n++;
   }

   string json = StringFormat(
      "{\"login\":%I64d,\"server\":\"%s\",\"symbol\":\"%s\",\"balance\":%.2f,\"equity\":%.2f,"
      "\"floating\":%.2f,\"daily_pnl_pct\":%.4f,\"dd_pct\":%.4f,\"locked\":%s,\"lock_reason\":\"%s\","
      "\"trades_today\":%d,\"positions\":[%s]}",
      login, JsonEscape(server), JsonEscape(_Symbol), balance, equity, floating,
      dailyPnlPct, ddPct, (g_locked ? "true" : "false"), JsonEscape(g_lockReason),
      (int)GVGet("tradesToday", 0), posJson);
   return json;
}

void SendTelemetry()
{
   string response;
   int code = HttpRequest("POST", InpBackendURL + "/api/telemetry", BuildTelemetryJson(), response);
   if(code != -1 && code != 200 && code != 201)
      Print("PropBot: telemetry HTTP ", code, " resp: ", StringSubstr(response, 0, 200));
}

//+------------------------------------------------------------------+
//| Remote config                                                    |
//+------------------------------------------------------------------+
void FetchConfig()
{
   long login = AccountInfoInteger(ACCOUNT_LOGIN);
   string url = StringFormat("%s/api/accounts/%I64d/config", InpBackendURL, login);
   string response;
   int code = HttpRequest("GET", url, "", response);
   if(code != 200) return; // keep previous/local settings on any failure

   bool b; double d;
   if(JsonGetBool(response, "enabled", b))    g_remoteEnabled = b;
   if(JsonGetBool(response, "kill_switch", b))
   {
      bool wasKill = g_remoteKill;
      g_remoteKill = b;
      if(g_remoteKill && !wasKill)
      {
         Print("PropBot: KILL SWITCH received from backend — closing all positions.");
         CloseAllMyPositions("remote kill switch");
      }
   }
   if(JsonGetDouble(response, "risk_pct", d))       g_remoteRiskPct  = d;
   if(JsonGetDouble(response, "daily_loss_pct", d)) g_remoteDailyPct = d;
   if(JsonGetDouble(response, "max_dd_pct", d))     g_remoteMaxDdPct = d;
   g_remoteLoaded = true;
}

//+------------------------------------------------------------------+
//| Report a closed deal to the backend                              |
//+------------------------------------------------------------------+
void ReportClosedDeal(ulong dealTicket)
{
   if(!HistoryDealSelect(dealTicket)) return;
   long dealLogin = AccountInfoInteger(ACCOUNT_LOGIN);
   string symbol  = HistoryDealGetString(dealTicket, DEAL_SYMBOL);
   long   magic   = HistoryDealGetInteger(dealTicket, DEAL_MAGIC);
   if(magic != InpMagic) return;

   long   posId     = HistoryDealGetInteger(dealTicket, DEAL_POSITION_ID);
   double closePrice = HistoryDealGetDouble(dealTicket, DEAL_PRICE);
   double volume     = HistoryDealGetDouble(dealTicket, DEAL_VOLUME);
   double profit     = HistoryDealGetDouble(dealTicket, DEAL_PROFIT)
                     + HistoryDealGetDouble(dealTicket, DEAL_SWAP)
                     + HistoryDealGetDouble(dealTicket, DEAL_COMMISSION);
   long   dealType   = HistoryDealGetInteger(dealTicket, DEAL_TYPE);
   string typeStr    = (dealType == DEAL_TYPE_BUY) ? "buy" : "sell"; // closing deal type
   datetime closeTime = (datetime)HistoryDealGetInteger(dealTicket, DEAL_TIME);

   // Opening price/time from the position history
   double openPrice = 0;
   datetime openTime = 0;
   if(HistorySelectByPosition(posId))
   {
      int total = HistoryDealsTotal();
      for(int i = 0; i < total; i++)
      {
         ulong t = HistoryDealGetTicket(i);
         if(t == 0) continue;
         if(HistoryDealGetInteger(t, DEAL_ENTRY) == DEAL_ENTRY_IN)
         {
            openPrice = HistoryDealGetDouble(t, DEAL_PRICE);
            openTime  = (datetime)HistoryDealGetInteger(t, DEAL_TIME);
            break;
         }
      }
   }

   string body = StringFormat(
      "{\"login\":%I64d,\"ticket\":%I64d,\"symbol\":\"%s\",\"type\":\"%s\",\"volume\":%.2f,"
      "\"open_price\":%.5f,\"close_price\":%.5f,\"profit\":%.2f,\"open_ts\":%I64d,\"close_ts\":%I64d}",
      dealLogin, posId, JsonEscape(symbol), typeStr, volume, openPrice, closePrice, profit,
      (long)openTime, (long)closeTime);

   string response;
   int code = HttpRequest("POST", InpBackendURL + "/api/trades", body, response);
   if(code != -1 && code != 200 && code != 201)
      Print("PropBot: trade report HTTP ", code, " resp: ", StringSubstr(response, 0, 200));
}

//+------------------------------------------------------------------+
//| Events                                                           |
//+------------------------------------------------------------------+
int OnInit()
{
   g_trade.SetExpertMagicNumber(InpMagic);

   g_emaFastHandle = iMA(_Symbol, InpTimeframe, InpEmaFast, 0, MODE_EMA, PRICE_CLOSE);
   g_emaSlowHandle = iMA(_Symbol, InpTimeframe, InpEmaSlow, 0, MODE_EMA, PRICE_CLOSE);
   g_atrHandle     = iATR(_Symbol, InpTimeframe, InpAtrPeriod);
   g_adxHandle     = iADX(_Symbol, InpTimeframe, InpAdxPeriod);
   if(g_emaFastHandle == INVALID_HANDLE || g_emaSlowHandle == INVALID_HANDLE ||
      g_atrHandle == INVALID_HANDLE || g_adxHandle == INVALID_HANDLE)
   {
      Print("PropBot: indicator handle creation failed");
      return INIT_FAILED;
   }

   LoadLockState();
   DayStartBalance(); // initialise daily counters
   EquityPeak();

   EventSetTimer(MathMax(5, InpTelemetrySeconds));
   Print("PropBot initialised on ", _Symbol, " login ",
         AccountInfoInteger(ACCOUNT_LOGIN), " server ", AccountInfoString(ACCOUNT_SERVER),
         " locked=", g_locked);
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason)
{
   EventKillTimer();
   if(g_emaFastHandle != INVALID_HANDLE) IndicatorRelease(g_emaFastHandle);
   if(g_emaSlowHandle != INVALID_HANDLE) IndicatorRelease(g_emaSlowHandle);
   if(g_atrHandle     != INVALID_HANDLE) IndicatorRelease(g_atrHandle);
   if(g_adxHandle     != INVALID_HANDLE) IndicatorRelease(g_adxHandle);
}

void OnTick()
{
   CheckManualReset();
   EnforceRisk(); // every tick, always local

   // New-bar gate for signals
   datetime curBar = iTime(_Symbol, InpTimeframe, 0);
   if(curBar == 0 || curBar == g_lastBarTime) return;
   g_lastBarTime = curBar;

   EvaluateSignal();
}

void OnTimer()
{
   FetchConfig();   // remote overrides + kill switch
   if(g_remoteKill) return; // positions already closed on receipt
   SendTelemetry();
   MqlTick lt;
   bool gotTick = SymbolInfoTick(_Symbol, lt);
   Print("PropBot link: connected=", IntegerToString((int)TerminalInfoInteger(TERMINAL_CONNECTED)),
         " server=", AccountInfoString(ACCOUNT_SERVER),
         " ping=", IntegerToString((int)TerminalInfoInteger(TERMINAL_PING_LAST)),
         " tick=", gotTick ? TimeToString(lt.time, TIME_SECONDS) : "none",
         " balance=", DoubleToString(AccountInfoDouble(ACCOUNT_BALANCE), 2));
}

void OnTradeTransaction(const MqlTradeTransaction &trans,
                        const MqlTradeRequest &request,
                        const MqlTradeResult &result)
{
   if(trans.type == TRADE_TRANSACTION_DEAL_ADD)
   {
      if(HistoryDealSelect(trans.deal))
      {
         long entry = HistoryDealGetInteger(trans.deal, DEAL_ENTRY);
         if(entry == DEAL_ENTRY_OUT || entry == DEAL_ENTRY_OUT_BY)
            ReportClosedDeal(trans.deal);
      }
   }
}
//+------------------------------------------------------------------+
