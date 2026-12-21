//+------------------------------------------------------------------+
//+ ai_trader_tirex.mq5
//+------------------------------------------------------------------+

#include <Trade\Trade.mqh>

#define MODEL_QUANTILES 9
#define TF_COUNT        6

input group "=== Model (must match ONNX) ==="
input string   ModelFilename     = "TiRex-2.onnx";
input bool     UseCPUOnly        = false;
input bool     OnnxDebugLogs     = false;
input int      HistoryBars       = 2048;   // config.json context_len
input int      FutureSlots       = 320;    // config.json future_len
input bool     FutureSlotsNaN    = true;   // true: NaN fill, false: repeat last close

input group "=== Consensus Timeframes (all ticked must agree) ==="
input bool     UseM5             = false;
input bool     UseM15            = false;
input bool     UseH1             = false;
input bool     UseH4             = true;
input bool     UseD1             = true;
input bool     UseW1             = false;

input group "=== AI Decision ==="
input int      ForecastSteps     = 32;     // horizon in bars, <= FutureSlots
input double   MinProbability    = 0.55;   // minimum model probability for the chosen side
input double   MaxMedianMovePct  = 20.0;   // reject forecasts whose median moves further than this
input bool     UseExpectancyFilter = false; // true: skip trades whose probability-weighted expectancy <= spread

input group "=== Execution ==="
input double   FixedVolume       = 0.5;    // lots per trade, 0 = risk-based sizing
input double   RiskPercent       = 0.5;    // used only when FixedVolume = 0
input int      MaxOpenTrades     = 5;     // open trades kept at any time (needs hedging account)
input int      TradesPerSignal   = 1;      // new trades opened per newly established consensus event
input int      MagicNumber       = 202401;
input int      DeviationPoints   = 20;
input double   MaxSpreadPoints   = 0;      // 0 = off

input group "=== Risk Management ==="
input double   SLPercent         = 2.0;    // stop loss distance as % of entry price
input double   TPPercent         = 50.0;   // take profit distance as % of entry price


struct Forecast
{
   double last;
   double median;      // median at final step -> AI take-profit
   double lowPath;     // lowest low-quantile over horizon -> AI long stop
   double highPath;    // highest high-quantile over horizon -> AI short stop
   double probUp;
   double sideProb;
   bool   consistent;
   int    direction;
};

CTrade          trade;
long            g_onnx = INVALID_HANDLE;
string          g_symbol;
int             g_total = 0;               // HistoryBars + FutureSlots
int             g_execIdx = -1;            // smallest ticked timeframe: trigger, levels, expiry
ENUM_TIMEFRAMES g_execTf;
datetime        g_lastBarTime = 0;
string          g_signalKey;
bool            g_firstEvaluation = true;

ENUM_TIMEFRAMES g_tfs[TF_COUNT];
bool            g_use[TF_COUNT];
bool            g_valid[TF_COUNT];
datetime        g_barTime[TF_COUNT];
Forecast        g_fc[TF_COUNT];

//+------------------------------------------------------------------+
string TFName(const ENUM_TIMEFRAMES tf)
{
   return StringSubstr(EnumToString(tf), 7);
}

//+------------------------------------------------------------------+
bool ValidateInputs()
{
   if(HistoryBars < 32 || FutureSlots < 32 || ForecastSteps < 4 ||
      ForecastSteps > FutureSlots)
   {
      Print("[INIT] Need HistoryBars>=32, FutureSlots>=32, 4<=ForecastSteps<=FutureSlots");
      return false;
   }

   if(!(UseM5 || UseM15 || UseH1 || UseH4 || UseD1 || UseW1))
   {
      Print("[INIT] Tick at least one consensus timeframe");
      return false;
   }

   if(MinProbability < 0.50 || MinProbability > 0.995 ||
      FixedVolume < 0.0 || RiskPercent <= 0.0 || DeviationPoints < 0 ||
      MaxSpreadPoints < 0.0 || MaxMedianMovePct <= 0.0 ||
      SLPercent <= 0.0 || SLPercent >= 100.0 ||
      TPPercent <= 0.0 || TPPercent >= 100.0 ||
      MaxOpenTrades < 1 || TradesPerSignal < 1)
   {
      Print("[INIT] Invalid input parameter");
      return false;
   }

   return true;
}

//+------------------------------------------------------------------+
double QuantileLevel(const int index)
{
   return (double)(index + 1) / (double)(MODEL_QUANTILES + 1);
}

//+------------------------------------------------------------------+
void ExtractStep(const float &output[], const int step, double &values[])
{
   ArrayResize(values, MODEL_QUANTILES);

   for(int q = 0; q < MODEL_QUANTILES; q++)
      values[q] = output[q * g_total + HistoryBars + step];

   ArraySort(values);
}

//+------------------------------------------------------------------+
double ProbabilityAbove(const double &values[], const double price)
{
   if(price <= values[0])
      return 1.0 - QuantileLevel(0);

   if(price >= values[MODEL_QUANTILES - 1])
      return 1.0 - QuantileLevel(MODEL_QUANTILES - 1);

   for(int q = 1; q < MODEL_QUANTILES; q++)
   {
      if(price <= values[q])
      {
         double span = values[q] - values[q - 1];
         double fraction = 0.5;

         if(span > 0.0)
            fraction = (price - values[q - 1]) / span;

         double cdf = QuantileLevel(q - 1) +
                      fraction * (QuantileLevel(q) - QuantileLevel(q - 1));

         return 1.0 - cdf;
      }
   }

   return 0.5;
}

//+------------------------------------------------------------------+
void ReleaseModel()
{
   if(g_onnx != INVALID_HANDLE)
   {
      OnnxRelease(g_onnx);
      g_onnx = INVALID_HANDLE;
   }
}

//+------------------------------------------------------------------+
bool LoadONNXModel()
{
   PrintFormat("[ONNX] Expecting: %s\\MQL5\\Files\\%s",
               TerminalInfoString(TERMINAL_DATA_PATH),
               ModelFilename);

   if(!FileIsExist(ModelFilename))
   {
      Print("[ONNX] Model not found in MQL5\\Files");
      return false;
   }

   uint flags = ONNX_DEFAULT;

   if(UseCPUOnly)
      flags |= ONNX_USE_CPU_ONLY;

   if(OnnxDebugLogs)
      flags |= ONNX_LOGLEVEL_INFO;

   ResetLastError();
   g_onnx = OnnxCreate(ModelFilename, flags);

   if(g_onnx == INVALID_HANDLE)
   {
      PrintFormat("[ONNX] OnnxCreate failed. Error: %d", GetLastError());
      return false;
   }

   if(OnnxGetInputCount(g_onnx) != 3)
   {
      PrintFormat("[ONNX] Expected 3 inputs, model has %d", OnnxGetInputCount(g_onnx));
      ReleaseModel();
      return false;
   }

   long shapeContext[] = {1, g_total};
   long shapeGroup[]   = {1};
   long shapeMask[]    = {1};
   long shapeOut[]     = {1, MODEL_QUANTILES, g_total};

   ResetLastError();

   bool ok =
      OnnxSetInputShape(g_onnx, 0, shapeContext) &&
      OnnxSetInputShape(g_onnx, 1, shapeGroup) &&
      OnnxSetInputShape(g_onnx, 2, shapeMask) &&
      OnnxSetOutputShape(g_onnx, 0, shapeOut);

   if(!ok)
   {
      PrintFormat("[ONNX] Shape setup failed. Error: %d", GetLastError());
      ReleaseModel();
      return false;
   }

   PrintFormat("[ONNX] Ready. History %d | Future slots %d | Quantiles %d | Horizon %d",
               HistoryBars, FutureSlots, MODEL_QUANTILES, ForecastSteps);

   return true;
}

//+------------------------------------------------------------------+
bool RunForecast(const ENUM_TIMEFRAMES tf, Forecast &fc)
{
   fc.direction = 0;
   fc.consistent = false;

   MqlRates rates[];
   ArraySetAsSeries(rates, false);

   int copied = CopyRates(g_symbol, tf, 1, HistoryBars, rates);

   if(copied < HistoryBars)
   {
      PrintFormat("[ERROR] %s: need %d closed bars, got %d", TFName(tf), HistoryBars, copied);
      return false;
   }

   float series[];
   ArrayResize(series, g_total);

   for(int i = 0; i < HistoryBars; i++)
   {
      series[i] = (float)rates[i].close;

      if(!MathIsValidNumber(series[i]) || series[i] <= 0.0)
      {
         PrintFormat("[ERROR] %s: invalid close at index %d", TFName(tf), i);
         return false;
      }
   }

   float fill = FutureSlotsNaN ? (float)MathArcsin(2.0) : series[HistoryBars - 1];

   for(int i = HistoryBars; i < g_total; i++)
      series[i] = fill;

   float group[1];
   bool  mask[1];
   group[0] = 1.0f;
   mask[0]  = true;

   float output[];
   ArrayResize(output, MODEL_QUANTILES * g_total);

   ResetLastError();

   if(!OnnxRun(g_onnx, ONNX_NO_CONVERSION, series, group, mask, output))
   {
      PrintFormat("[ERROR] %s: OnnxRun failed. Error: %d", TFName(tf), GetLastError());
      return false;
   }

   for(int q = 0; q < MODEL_QUANTILES; q++)
      for(int s = 0; s < ForecastSteps; s++)
         if(!MathIsValidNumber(output[q * g_total + HistoryBars + s]))
         {
            PrintFormat("[ERROR] %s: non-finite model output in forecast window", TFName(tf));
            return false;
         }

   int mid = MODEL_QUANTILES / 2;
   int fullStep = ForecastSteps - 1;

   double values[];
   double vFull[];
   bool allAbove = true;
   bool allBelow = true;

   fc.last = (double)series[HistoryBars - 1];
   fc.lowPath = DBL_MAX;
   fc.highPath = -DBL_MAX;

   for(int s = 0; s < ForecastSteps; s++)
   {
      ExtractStep(output, s, values);

      if(values[0] < fc.lowPath)
         fc.lowPath = values[0];

      if(values[MODEL_QUANTILES - 1] > fc.highPath)
         fc.highPath = values[MODEL_QUANTILES - 1];

      if(values[mid] <= fc.last)
         allAbove = false;

      if(values[mid] >= fc.last)
         allBelow = false;

      if(s == fullStep)
         ArrayCopy(vFull, values);
   }

   fc.median = vFull[mid];
   fc.consistent = allAbove || allBelow;

   if(MathAbs(fc.median / fc.last - 1.0) * 100.0 > MaxMedianMovePct)
   {
      PrintFormat("[ERROR] %s: median %.5f is more than %.1f%% from last %.5f: output misaligned",
                  TFName(tf), fc.median, MaxMedianMovePct, fc.last);
      return false;
   }

   fc.probUp = ProbabilityAbove(vFull, fc.last);

   int side = (fc.median > fc.last) ? 1 : -1;

   fc.sideProb = (side == 1) ? fc.probUp : 1.0 - fc.probUp;

   fc.direction = (fc.sideProb >= MinProbability && fc.consistent) ? side : 0;

   PrintFormat(
      "[FORECAST] %s Last %.5f | Median %.5f | Low %.5f | High %.5f | P(up) %.3f | Side P %.3f | Path %s | Dir %d",
      TFName(tf), fc.last, fc.median, fc.lowPath, fc.highPath, fc.probUp, fc.sideProb,
      fc.consistent ? "Y" : "N", fc.direction);

   return true;
}

//+------------------------------------------------------------------+
double PriceFloor(const double price)
{
   double tickSize = SymbolInfoDouble(g_symbol, SYMBOL_TRADE_TICK_SIZE);
   int digits = (int)SymbolInfoInteger(g_symbol, SYMBOL_DIGITS);

   return NormalizeDouble(
      MathFloor(price / tickSize + 0.000000001) * tickSize, digits);
}

//+------------------------------------------------------------------+
double PriceCeil(const double price)
{
   double tickSize = SymbolInfoDouble(g_symbol, SYMBOL_TRADE_TICK_SIZE);
   int digits = (int)SymbolInfoInteger(g_symbol, SYMBOL_DIGITS);

   return NormalizeDouble(
      MathCeil(price / tickSize - 0.000000001) * tickSize, digits);
}

//+------------------------------------------------------------------+
int VolumeDigits(const double step)
{
   int digits = 0;
   double value = step;

   while(digits < 8 && MathAbs(value - MathRound(value)) > 0.00000001)
   {
      value *= 10.0;
      digits++;
   }

   return digits;
}

//+------------------------------------------------------------------+
double NormalizeLots(const double requestedLots)
{
   double step   = SymbolInfoDouble(g_symbol, SYMBOL_VOLUME_STEP);
   double minLot = SymbolInfoDouble(g_symbol, SYMBOL_VOLUME_MIN);
   double maxLot = SymbolInfoDouble(g_symbol, SYMBOL_VOLUME_MAX);

   if(step <= 0.0 || minLot <= 0.0 || maxLot <= 0.0 || requestedLots < minLot)
      return 0.0;

   double lots = MathMin(requestedLots, maxLot);
   lots = MathFloor(lots / step + 0.000000001) * step;

   if(lots < minLot)
      return 0.0;

   return NormalizeDouble(lots, VolumeDigits(step));
}

//+------------------------------------------------------------------+
double CalculateLots(const int direction, const double entry, const double stop)
{
   if(FixedVolume > 0.0)
      return NormalizeLots(FixedVolume);

   double riskMoney = AccountInfoDouble(ACCOUNT_EQUITY) * RiskPercent / 100.0;

   if(riskMoney <= 0.0)
      return 0.0;

   double profit = 0.0;

   if(!OrderCalcProfit(direction == 1 ? ORDER_TYPE_BUY : ORDER_TYPE_SELL,
                       g_symbol, 1.0, entry, stop, profit))
   {
      PrintFormat("[SIZING] OrderCalcProfit failed. Error: %d", GetLastError());
      return 0.0;
   }

   double lossPerLot = MathAbs(profit);

   if(lossPerLot <= 0.0)
      return 0.0;

   double lots = NormalizeLots(riskMoney / lossPerLot);

   if(lots <= 0.0 || lossPerLot * lots > riskMoney)
   {
      PrintFormat("[SIZING] Risk budget %.2f too small for minimum volume", riskMoney);
      return 0.0;
   }

   return lots;
}

//+------------------------------------------------------------------+
//| Risk levels: SL and TP are percentages of the actual entry price |
//| Expectancy gate is optional (UseExpectancyFilter)                 |
//+------------------------------------------------------------------+
bool BuildLevels(const int direction, const Forecast &fc, const MqlTick &tick,
                 double &entry, double &sl, double &tp)
{
   double point    = SymbolInfoDouble(g_symbol, SYMBOL_POINT);
   double tickSize = SymbolInfoDouble(g_symbol, SYMBOL_TRADE_TICK_SIZE);

   if(point <= 0.0 || tickSize <= 0.0)
      return false;

   double spread = tick.ask - tick.bid;
   double stopsLevel =
      (double)SymbolInfoInteger(g_symbol, SYMBOL_TRADE_STOPS_LEVEL) * point;

   double minSL = stopsLevel + spread + tickSize;
   double minTP = stopsLevel + tickSize;

   entry = (direction == 1) ? tick.ask : tick.bid;

   if(direction == 1)
   {
      sl = PriceFloor(entry * (1.0 - SLPercent / 100.0));
      tp = PriceCeil(entry * (1.0 + TPPercent / 100.0));
   }
   else
   {
      sl = PriceCeil(entry * (1.0 + SLPercent / 100.0));
      tp = PriceFloor(entry * (1.0 - TPPercent / 100.0));
   }

   double slDist = (direction == 1) ? entry - sl : sl - entry;
   double tpDist = (direction == 1) ? tp - entry : entry - tp;

   if(slDist < minSL)
   {
      sl = (direction == 1) ? PriceFloor(entry - minSL) : PriceCeil(entry + minSL);
      slDist = (direction == 1) ? entry - sl : sl - entry;
   }

   if(tpDist < minTP || slDist <= 0.0 || tpDist <= 0.0)
   {
      PrintFormat("[RISK] Levels invalid: TP dist %.5f (min %.5f), SL dist %.5f",
                  tpDist, minTP, slDist);
      return false;
   }

   if(UseExpectancyFilter)
   {
      double expectancy =
         fc.sideProb * tpDist - (1.0 - fc.sideProb) * slDist;

      if(expectancy <= spread)
      {
         PrintFormat("[AI] Expectancy %.5f <= spread %.5f, no trade", expectancy, spread);
         return false;
      }
   }

   return true;
}

//+------------------------------------------------------------------+
bool TradeAccepted()
{
   uint code = trade.ResultRetcode();

   return code == TRADE_RETCODE_DONE ||
          code == TRADE_RETCODE_DONE_PARTIAL ||
          code == TRADE_RETCODE_PLACED;
}

//+------------------------------------------------------------------+
int CountPositions()
{
   int count = 0;

   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong t = PositionGetTicket(i);

      if(t == 0)
         continue;

      if(PositionGetString(POSITION_SYMBOL) == g_symbol &&
         PositionGetInteger(POSITION_MAGIC) == MagicNumber)
         count++;
   }

   return count;
}

//+------------------------------------------------------------------+
void OpenTrades(const int direction, const Forecast &fc)
{
   int room = MaxOpenTrades - CountPositions();

   if(room <= 0)
      return;

   int count = MathMin(room, TradesPerSignal);

   long tradeMode = SymbolInfoInteger(g_symbol, SYMBOL_TRADE_MODE);

   if(tradeMode == SYMBOL_TRADE_MODE_DISABLED ||
      tradeMode == SYMBOL_TRADE_MODE_CLOSEONLY ||
      (direction == 1 && tradeMode == SYMBOL_TRADE_MODE_SHORTONLY) ||
      (direction == -1 && tradeMode == SYMBOL_TRADE_MODE_LONGONLY))
   {
      Print("[FILTER] Symbol does not allow this direction");
      return;
   }

   MqlTick tick;

   if(!SymbolInfoTick(g_symbol, tick) || tick.ask <= 0.0 ||
      tick.bid <= 0.0 || tick.ask < tick.bid)
   {
      Print("[ERROR] Invalid quote");
      return;
   }

   double point = SymbolInfoDouble(g_symbol, SYMBOL_POINT);

   if(MaxSpreadPoints > 0.0 && (tick.ask - tick.bid) / point > MaxSpreadPoints)
   {
      Print("[FILTER] Spread too wide");
      return;
   }

   double entry, sl, tp;

   if(!BuildLevels(direction, fc, tick, entry, sl, tp))
      return;

   double lots = CalculateLots(direction, entry, sl);

   if(lots <= 0.0)
   {
      Print("[SIZING] Volume rounds to zero, check FixedVolume against symbol min/step/max");
      return;
   }

   for(int k = 0; k < count; k++)
   {
      PrintFormat("[TRADE] %s lots=%.4f entry=%.5f SL=%.5f TP=%.5f P=%.3f open=%d/%d",
                  direction == 1 ? "BUY" : "SELL", lots, entry, sl, tp, fc.sideProb,
                  CountPositions() + 1, MaxOpenTrades);

      bool sent = (direction == 1)
         ? trade.Buy(lots, g_symbol, 0.0, sl, tp, "TiRex2")
         : trade.Sell(lots, g_symbol, 0.0, sl, tp, "TiRex2");

      if(!(sent && TradeAccepted()))
      {
         PrintFormat("[FAILED] Retcode %u | %s",
                     trade.ResultRetcode(), trade.ResultRetcodeDescription());
         return;
      }
   }
}

//+------------------------------------------------------------------+
//| Exit rules: horizon expiry on the execution timeframe, or a       |
//| unanimous consensus in the opposite direction                     |
//+------------------------------------------------------------------+
void ManagePositions(const int consensus)
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);

      if(ticket == 0)
         continue;

      if(PositionGetString(POSITION_SYMBOL) != g_symbol ||
         PositionGetInteger(POSITION_MAGIC) != MagicNumber)
         continue;

      int side = (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY) ? 1 : -1;
      datetime opened = (datetime)PositionGetInteger(POSITION_TIME);

      bool expired = iBarShift(g_symbol, g_execTf, opened, false) >= ForecastSteps;
      bool reversed = consensus != 0 && consensus != side;

      if(!(expired || reversed))
         continue;

      bool sent = trade.PositionClose(ticket);

      PrintFormat("[EXIT] %s ticket %I64u | %s",
                  expired ? "Horizon expired" : "Consensus reversal", ticket,
                  (sent && TradeAccepted()) ? "closed" : trade.ResultRetcodeDescription());
   }
}

//+------------------------------------------------------------------+
int OnInit()
{
   g_symbol = Symbol();
   g_total = HistoryBars + FutureSlots;
   g_signalKey = StringFormat("TR2.%I64d.%d.%s",
                              AccountInfoInteger(ACCOUNT_LOGIN),
                              MagicNumber,
                              g_symbol);
   g_firstEvaluation = true;

   PrintFormat("[INIT] TiRex-2 EA | %s", g_symbol);

   if(!ValidateInputs())
      return INIT_PARAMETERS_INCORRECT;

   if(MaxOpenTrades > 1 &&
      (ENUM_ACCOUNT_MARGIN_MODE)AccountInfoInteger(ACCOUNT_MARGIN_MODE) != ACCOUNT_MARGIN_MODE_RETAIL_HEDGING)
   {
      Print("[INIT] MaxOpenTrades > 1 needs a hedging account: netting merges positions into one");
      return INIT_FAILED;
   }

   g_tfs[0] = PERIOD_M5;   g_use[0] = UseM5;
   g_tfs[1] = PERIOD_M15;  g_use[1] = UseM15;
   g_tfs[2] = PERIOD_H1;   g_use[2] = UseH1;
   g_tfs[3] = PERIOD_H4;   g_use[3] = UseH4;
   g_tfs[4] = PERIOD_D1;   g_use[4] = UseD1;
   g_tfs[5] = PERIOD_W1;   g_use[5] = UseW1;

   g_execIdx = -1;

   for(int i = 0; i < TF_COUNT; i++)
   {
      g_valid[i] = false;
      g_barTime[i] = 0;

      if(g_use[i] && g_execIdx < 0)
         g_execIdx = i;
   }

   g_execTf = g_tfs[g_execIdx];

   PrintFormat("[INIT] Execution timeframe %s | Max open %d | Volume %.4f",
               TFName(g_execTf), MaxOpenTrades, FixedVolume);

   if(!LoadONNXModel())
      return INIT_FAILED;

   trade.SetExpertMagicNumber((ulong)MagicNumber);
   trade.SetDeviationInPoints((ulong)DeviationPoints);
   trade.SetTypeFillingBySymbol(g_symbol);
   trade.SetAsyncMode(false);

   return INIT_SUCCEEDED;
}

//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
   ReleaseModel();
}

//+------------------------------------------------------------------+
void OnTick()
{
   datetime barTime = iTime(g_symbol, g_execTf, 0);

   if(barTime == 0 || barTime == g_lastBarTime)
      return;

   g_lastBarTime = barTime;

   for(int i = 0; i < TF_COUNT; i++)
   {
      if(!g_use[i])
         continue;

      datetime t = iTime(g_symbol, g_tfs[i], 0);

      if(t == 0 || t == g_barTime[i])
         continue;

      g_valid[i] = RunForecast(g_tfs[i], g_fc[i]);

      if(g_valid[i])
         g_barTime[i] = t;
   }

   int consensus = 0;
   bool agree = true;
   string summary = "";

   for(int i = 0; i < TF_COUNT; i++)
   {
      if(!g_use[i])
         continue;

      int dir = g_valid[i] ? g_fc[i].direction : 0;

      summary += StringFormat("%s:%+d ", TFName(g_tfs[i]), dir);

      if(dir == 0 || (consensus != 0 && dir != consensus))
         agree = false;
      else
         consensus = dir;
   }

   if(!agree)
      consensus = 0;

   PrintFormat("[CONSENSUS] %s-> %+d | open %d/%d",
               summary, consensus, CountPositions(), MaxOpenTrades);

   ManagePositions(consensus);

   if(g_firstEvaluation)
   {
      GlobalVariableSet(g_signalKey, (double)consensus);
      GlobalVariablesFlush();
      g_firstEvaluation = false;

      PrintFormat("[SIGNAL] Startup baseline recorded (%+d). No entry on attach/restart.",
                  consensus);
      return;
   }

   int previousConsensus = (int)GlobalVariableGet(g_signalKey);

   if(consensus != previousConsensus)
   {
      GlobalVariableSet(g_signalKey, (double)consensus);
      GlobalVariablesFlush();

      PrintFormat("[SIGNAL] Consensus transition %+d -> %+d",
                  previousConsensus, consensus);

      if(consensus != 0)
         OpenTrades(consensus, g_fc[g_execIdx]);
   }
}
//+------------------------------------------------------------------+