//+------------------------------------------------------------------+
//| TraderaSync.mq4 — sends your MetaTrader 4 trades to Tradera      |
//|                                                                  |
//| Attach to any one chart. It never places, changes or closes      |
//| orders: it only reads your open trades and history and sends     |
//| them to your own Tradera journal.                                |
//|                                                                  |
//| Setup: Tools > Options > Expert Advisors > tick "Allow           |
//| WebRequest for listed URL" and add your Tradera address.         |
//+------------------------------------------------------------------+
#property copyright   "Tradera"
#property link        "https://tradera-221.netlify.app"
#property version     "1.00"
#property description "Logs your trades in your Tradera journal automatically. Read-only: it never trades."
#property strict

input string TraderaKey   = "";                                 // Connector key (Tradera > Journal > MetaTrader)
input string TraderaUrl   = "https://tradera-221.netlify.app";  // Tradera address
input int    HistoryDays  = 30;                                 // Days of history to send the first time
input int    CheckSeconds = 30;                                 // Check for changes every (seconds)

string   g_lastPayload = "";
datetime g_lastSent    = 0;
bool     g_firstDone   = false;

//+------------------------------------------------------------------+
int OnInit()
  {
   if(StringLen(TraderaKey) < 40)
     {
      Alert("Tradera: paste your connector key from Tradera > Journal > MetaTrader into this EA's inputs.");
      return(INIT_PARAMETERS_INCORRECT);
     }
   EventSetTimer(MathMax(10, CheckSeconds));
   Comment("Tradera: connecting...");
   return(INIT_SUCCEEDED);
  }

void OnDeinit(const int reason)
  {
   EventKillTimer();
   Comment("");
  }

void OnTimer()
  {
   Sync();
  }

void OnTick()
  {
   // Everything happens on the timer.
  }

//+------------------------------------------------------------------+
string Esc(string s)
  {
   StringReplace(s, "\\", "\\\\");
   StringReplace(s, "\"", "\\\"");
   return(s);
  }

datetime ToUtc(datetime t)
  {
   long offset = (long)MathRound((double)(TimeCurrent() - TimeGMT()) / 900.0) * 900;
   return((datetime)(t - offset));
  }

string Tm(datetime t)
  {
   if(t <= 0)
      return("");
   return(TimeToString(ToUtc(t), TIME_DATE | TIME_SECONDS));
  }

string Item(string state)
  {
   string sym = OrderSymbol();
   int dg = (int)MarketInfo(sym, MODE_DIGITS);
   if(dg <= 0)
      dg = 5;
   bool closed = (state == "closed");
   string j = "{";
   j += "\"ticket\":\"" + IntegerToString(OrderTicket()) + "\",";
   j += "\"symbol\":\"" + Esc(sym) + "\",";
   j += "\"type\":\"" + (OrderType() == OP_BUY ? "buy" : "sell") + "\",";
   j += "\"volume\":" + DoubleToString(OrderLots(), 2) + ",";
   j += "\"openPrice\":" + DoubleToString(OrderOpenPrice(), dg) + ",";
   j += "\"openTime\":\"" + Tm(OrderOpenTime()) + "\",";
   j += "\"sl\":" + DoubleToString(OrderStopLoss(), dg) + ",";
   j += "\"tp\":" + DoubleToString(OrderTakeProfit(), dg) + ",";
   j += "\"closePrice\":" + DoubleToString(closed ? OrderClosePrice() : 0, dg) + ",";
   j += "\"closeTime\":\"" + (closed ? Tm(OrderCloseTime()) : "") + "\",";
   j += "\"profit\":" + DoubleToString(OrderProfit(), 2) + ",";
   j += "\"commission\":" + DoubleToString(OrderCommission(), 2) + ",";
   j += "\"swap\":" + DoubleToString(OrderSwap(), 2) + ",";
   j += "\"state\":\"" + state + "\",";
   j += "\"comment\":\"" + Esc(OrderComment()) + "\"";
   j += "}";
   return(j);
  }

void Sync()
  {
   string items = "";
   int count = 0;

   for(int i = OrdersTotal() - 1; i >= 0; i--)
     {
      if(!OrderSelect(i, SELECT_BY_POS, MODE_TRADES))
         continue;
      if(OrderType() != OP_BUY && OrderType() != OP_SELL)
         continue;
      items += (count > 0 ? "," : "") + Item("open");
      count++;
     }

   int days = g_firstDone ? 3 : MathMax(1, HistoryDays);
   datetime from = TimeCurrent() - days * 86400;
   for(int i = OrdersHistoryTotal() - 1; i >= 0 && count < 1500; i--)
     {
      if(!OrderSelect(i, SELECT_BY_POS, MODE_HISTORY))
         continue;
      if(OrderType() != OP_BUY && OrderType() != OP_SELL)
         continue;
      if(OrderCloseTime() < from)
         continue;
      items += (count > 0 ? "," : "") + Item("closed");
      count++;
     }

   string body = "{\"platform\":\"mt4\",";
   body += "\"account\":\"" + IntegerToString(AccountNumber()) + "\",";
   body += "\"server\":\"" + Esc(AccountServer()) + "\",";
   body += "\"company\":\"" + Esc(AccountCompany()) + "\",";
   body += "\"currency\":\"" + Esc(AccountCurrency()) + "\",";
   body += "\"trades\":[" + items + "]}";

   if(g_firstDone && body == g_lastPayload && TimeLocal() - g_lastSent < 600)
      return;

   if(Send(body, count))
     {
      g_lastPayload = body;
      g_lastSent = TimeLocal();
      g_firstDone = true;
     }
  }

bool Send(string body, int count)
  {
   string url = TraderaUrl;
   while(StringLen(url) > 0 && StringSubstr(url, StringLen(url) - 1, 1) == "/")
      url = StringSubstr(url, 0, StringLen(url) - 1);
   url += "/api/mt/sync";

   char data[];
   char result[];
   string resultHeaders;
   int len = StringToCharArray(body, data, 0, WHOLE_ARRAY, CP_UTF8);
   if(len > 0)
      ArrayResize(data, len - 1);
   string headers = "Content-Type: application/json\r\nX-Tradera-Connector: " + TraderaKey + "\r\n";

   ResetLastError();
   int code = WebRequest("POST", url, headers, 20000, data, result, resultHeaders);
   if(code == -1)
     {
      int err = GetLastError();
      if(err == 4060 || err == 4014)
         Comment("Tradera: allow this address first: Tools > Options > Expert Advisors > Allow WebRequest > add " + TraderaUrl);
      else
         Comment("Tradera: can't reach Tradera (error " + IntegerToString(err) + "). Will retry.");
      return(false);
     }
   if(code == 401)
     {
      Comment("Tradera: connector key not recognised. Copy it again from Tradera > Journal > MetaTrader.");
      return(false);
     }
   if(code != 200)
     {
      Comment("Tradera: sync failed (HTTP " + IntegerToString(code) + "). Will retry.");
      return(false);
     }
   Comment("Tradera: synced " + IntegerToString(count) + " trades at " + TimeToString(TimeLocal(), TIME_MINUTES));
   return(true);
  }
//+------------------------------------------------------------------+
