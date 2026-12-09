//+------------------------------------------------------------------+
//| TraderaSync.mq5 — sends your MetaTrader 5 trades to Tradera      |
//|                                                                  |
//| Attach to any one chart. It never places, changes or closes      |
//| trades: it only reads your account history and open positions    |
//| and sends them to your own Tradera journal.                      |
//|                                                                  |
//| Setup: Tools > Options > Expert Advisors > tick "Allow           |
//| WebRequest for listed URL" and add your Tradera address.         |
//+------------------------------------------------------------------+
#property copyright   "Tradera"
#property link        "https://tradera-221.netlify.app"
#property version     "1.00"
#property description "Logs your trades in your Tradera journal automatically. Read-only: it never trades."

input string TraderaKey   = "";                                 // Connector key (Tradera > Journal > MetaTrader)
input string TraderaUrl   = "https://tradera-221.netlify.app";  // Tradera address
input int    HistoryDays  = 30;                                 // Days of history to send the first time
input int    CheckSeconds = 30;                                 // Check for changes every (seconds)

string   g_lastPayload = "";
datetime g_lastSent    = 0;
bool     g_firstDone   = false;
bool     g_dirty       = true;
datetime g_lastCheck   = 0;

//+------------------------------------------------------------------+
int OnInit()
  {
   if(StringLen(TraderaKey) < 40)
     {
      Alert("Tradera: paste your connector key from Tradera > Journal > MetaTrader into this EA's inputs.");
      return(INIT_PARAMETERS_INCORRECT);
     }
   EventSetTimer(5);
   Comment("Tradera: connecting...");
   return(INIT_SUCCEEDED);
  }

void OnDeinit(const int reason)
  {
   EventKillTimer();
   Comment("");
  }

void OnTradeTransaction(const MqlTradeTransaction &trans, const MqlTradeRequest &request, const MqlTradeResult &result)
  {
   if(trans.type == TRADE_TRANSACTION_DEAL_ADD || trans.type == TRADE_TRANSACTION_POSITION)
      g_dirty = true;
  }

void OnTimer()
  {
   datetime now = TimeLocal();
   if(!g_dirty && now - g_lastCheck < MathMax(10, CheckSeconds))
      return;
   g_lastCheck = now;
   g_dirty = false;
   Sync();
  }

//+------------------------------------------------------------------+
//| helpers                                                          |
//+------------------------------------------------------------------+
string Esc(string s)
  {
   StringReplace(s, "\\", "\\\\");
   StringReplace(s, "\"", "\\\"");
   return(s);
  }

// Server time -> UTC, rounded to the broker's quarter-hour offset.
datetime ToUtc(datetime t)
  {
   long offset = (long)MathRound((double)(TimeTradeServer() - TimeGMT()) / 900.0) * 900;
   return((datetime)(t - offset));
  }

string Tm(datetime t)
  {
   if(t <= 0)
      return("");
   return(TimeToString(ToUtc(t), TIME_DATE | TIME_SECONDS));
  }

string Item(string ticket, string symbol, string type, double volume, double openPrice, datetime openTime,
            double sl, double tp, double closePrice, datetime closeTime, double profit, double commission,
            double swap, string state, string comment)
  {
   int dg = (int)SymbolInfoInteger(symbol, SYMBOL_DIGITS);
   if(dg <= 0)
      dg = 5;
   string j = "{";
   j += "\"ticket\":\"" + ticket + "\",";
   j += "\"symbol\":\"" + Esc(symbol) + "\",";
   j += "\"type\":\"" + type + "\",";
   j += "\"volume\":" + DoubleToString(volume, 2) + ",";
   j += "\"openPrice\":" + DoubleToString(openPrice, dg) + ",";
   j += "\"openTime\":\"" + Tm(openTime) + "\",";
   j += "\"sl\":" + DoubleToString(sl, dg) + ",";
   j += "\"tp\":" + DoubleToString(tp, dg) + ",";
   j += "\"closePrice\":" + DoubleToString(closePrice, dg) + ",";
   j += "\"closeTime\":\"" + Tm(closeTime) + "\",";
   j += "\"profit\":" + DoubleToString(profit, 2) + ",";
   j += "\"commission\":" + DoubleToString(commission, 2) + ",";
   j += "\"swap\":" + DoubleToString(swap, 2) + ",";
   j += "\"state\":\"" + state + "\",";
   j += "\"comment\":\"" + Esc(comment) + "\"";
   j += "}";
   return(j);
  }

//+------------------------------------------------------------------+
//| build and send                                                   |
//+------------------------------------------------------------------+
void Sync()
  {
   string items = "";
   int count = 0;

   // Open positions
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0)
         continue;
      long ptype = PositionGetInteger(POSITION_TYPE);
      if(ptype != POSITION_TYPE_BUY && ptype != POSITION_TYPE_SELL)
         continue;
      string sym = PositionGetString(POSITION_SYMBOL);
      long id = PositionGetInteger(POSITION_IDENTIFIER);
      string it = Item(IntegerToString(id), sym, ptype == POSITION_TYPE_BUY ? "buy" : "sell",
                       PositionGetDouble(POSITION_VOLUME), PositionGetDouble(POSITION_PRICE_OPEN),
                       (datetime)PositionGetInteger(POSITION_TIME), PositionGetDouble(POSITION_SL),
                       PositionGetDouble(POSITION_TP), 0, 0, PositionGetDouble(POSITION_PROFIT), 0,
                       PositionGetDouble(POSITION_SWAP), "open", PositionGetString(POSITION_COMMENT));
      items += (count > 0 ? "," : "") + it;
      count++;
     }

   // Closed positions: collect position ids from recent deals, then read each position's full history.
   int days = g_firstDone ? 3 : MathMax(1, HistoryDays);
   datetime from = TimeCurrent() - days * 86400;
   long ids[];
   ArrayResize(ids, 0);
   if(HistorySelect(from, TimeCurrent() + 86400))
     {
      int n = HistoryDealsTotal();
      for(int i = 0; i < n; i++)
        {
         ulong d = HistoryDealGetTicket(i);
         if(d == 0)
            continue;
         long dtype = HistoryDealGetInteger(d, DEAL_TYPE);
         if(dtype != DEAL_TYPE_BUY && dtype != DEAL_TYPE_SELL)
            continue;
         long entry = HistoryDealGetInteger(d, DEAL_ENTRY);
         if(entry == DEAL_ENTRY_IN)
            continue;
         long pos = HistoryDealGetInteger(d, DEAL_POSITION_ID);
         bool seen = false;
         for(int k = 0; k < ArraySize(ids); k++)
            if(ids[k] == pos) { seen = true; break; }
         if(!seen)
           {
            int sz = ArraySize(ids);
            ArrayResize(ids, sz + 1);
            ids[sz] = pos;
           }
        }
     }

   for(int k = 0; k < ArraySize(ids) && k < 1500; k++)
     {
      long pos = ids[k];
      if(PositionSelectByTicket((ulong)pos))
         continue; // still open (partly closed): sent above
      if(!HistorySelectByPosition(pos))
         continue;
      string sym = "", type = "", comment = "";
      double volume = 0, openPrice = 0, closePrice = 0, sl = 0, tp = 0, profit = 0, commission = 0, swap = 0;
      datetime openTime = 0, closeTime = 0;
      int n = HistoryDealsTotal();
      for(int i = 0; i < n; i++)
        {
         ulong d = HistoryDealGetTicket(i);
         if(d == 0)
            continue;
         long dtype = HistoryDealGetInteger(d, DEAL_TYPE);
         if(dtype != DEAL_TYPE_BUY && dtype != DEAL_TYPE_SELL)
            continue;
         long entry = HistoryDealGetInteger(d, DEAL_ENTRY);
         datetime t = (datetime)HistoryDealGetInteger(d, DEAL_TIME);
         double price = HistoryDealGetDouble(d, DEAL_PRICE);
         if(entry == DEAL_ENTRY_IN)
           {
            if(openTime == 0 || t < openTime)
              {
               openTime = t;
               openPrice = price;
               type = (dtype == DEAL_TYPE_BUY) ? "buy" : "sell";
               sym = HistoryDealGetString(d, DEAL_SYMBOL);
               comment = HistoryDealGetString(d, DEAL_COMMENT);
              }
            volume += HistoryDealGetDouble(d, DEAL_VOLUME);
           }
         else
           {
            if(t >= closeTime)
              {
               closeTime = t;
               closePrice = price;
              }
           }
         double dsl = HistoryDealGetDouble(d, DEAL_SL);
         double dtp = HistoryDealGetDouble(d, DEAL_TP);
         if(dsl > 0) sl = dsl;
         if(dtp > 0) tp = dtp;
         profit     += HistoryDealGetDouble(d, DEAL_PROFIT);
         swap       += HistoryDealGetDouble(d, DEAL_SWAP);
         commission += HistoryDealGetDouble(d, DEAL_COMMISSION) + HistoryDealGetDouble(d, DEAL_FEE);
        }
      if(type == "" || closeTime == 0)
         continue;
      string it = Item(IntegerToString(pos), sym, type, volume, openPrice, openTime, sl, tp, closePrice,
                       closeTime, profit, commission, swap, "closed", comment);
      items += (count > 0 ? "," : "") + it;
      count++;
     }

   string body = "{\"platform\":\"mt5\",";
   body += "\"account\":\"" + IntegerToString(AccountInfoInteger(ACCOUNT_LOGIN)) + "\",";
   body += "\"server\":\"" + Esc(AccountInfoString(ACCOUNT_SERVER)) + "\",";
   body += "\"company\":\"" + Esc(AccountInfoString(ACCOUNT_COMPANY)) + "\",";
   body += "\"currency\":\"" + Esc(AccountInfoString(ACCOUNT_CURRENCY)) + "\",";
   body += "\"trades\":[" + items + "]}";

   // Only send when something changed, plus a heartbeat every 10 minutes.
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
      ArrayResize(data, len - 1); // drop the trailing zero
   string headers = "Content-Type: application/json\r\nX-Tradera-Connector: " + TraderaKey + "\r\n";

   ResetLastError();
   int code = WebRequest("POST", url, headers, 20000, data, result, resultHeaders);
   if(code == -1)
     {
      int err = GetLastError();
      if(err == 4014)
         Comment("Tradera: allow this address first: Tools > Options > Expert Advisors > Allow WebRequest > add " + TraderaUrl);
      else
         Comment("Tradera: can't reach Tradera (error " + IntegerToString(err) + "). Will retry.");
      g_dirty = true;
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
