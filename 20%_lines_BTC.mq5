//+---------------------------------------------+
//|  20%_lines_BTCUSD.mq5                         |
//|  Copyright Su Nie                           |
//|  BSD-3-Clause License                       |
//|  https://www.github.com/can87683            |
//|                                             |
//+---------------------------------------------+
#property indicator_chart_window
#property indicator_buffers 0
#property indicator_plots   0

//--- Input parameters
input double  BaseValue = 10000;             // Base Price (0 = Auto-detect current price)
input double  PercentStep = 20;             // Percent Step (%)
input int     TotalLines = 50;              // Number of lines to draw
input int     LineWidth = 2;                // Line Width
input color   LineColor = clrRed;           // Line Color
input color   TextColor = clrYellow;        // Text Color (Yellow)
input int     TextDistanceFromRight = 60;   // Horizontal distance from right
input int     TextOffsetPixels = 0;         // Vertical distance above line
input int     FontSize = 10;                // Text Font Size

double        UsedBaseValue;

int OnInit()
{
    UsedBaseValue = 0;
    EventSetTimer(1);
    BuildObjects();
    Refresh();
    return(INIT_SUCCEEDED);
}

void OnDeinit(const int reason)
{
    EventKillTimer();
    if(reason != REASON_CHARTCHANGE)
    {
        DeleteAllObjects();
        ChartRedraw(0);
    }
}

int OnCalculate(const int rates_total, const int prev_calculated, const datetime &time[],
                const double &open[], const double &high[], const double &low[],
                const double &close[], const long &tick_volume[], const long &volume[],
                const int &spread[])
{
    Refresh();
    return(rates_total);
}

void OnTimer()
{
    Refresh();
}

void OnChartEvent(const int id, const long &lparam, const double &dparam, const string &sparam)
{
    if(id == CHARTEVENT_CHART_CHANGE)
        Refresh();
}

double LinePrice(const int i)
{
    return(UsedBaseValue * (1.0 + (PercentStep / 100.0) * i));
}

bool ObjectsIntact()
{
    for(int i = 0; i < TotalLines; i++)
    {
        if(ObjectFind(0, "PLine_" + IntegerToString(i)) < 0) return(false);
        if(ObjectFind(0, "PLabel_" + IntegerToString(i)) < 0) return(false);
    }
    return(true);
}

void BuildObjects()
{
    if(UsedBaseValue <= 0)
    {
        if(BaseValue > 0)
            UsedBaseValue = BaseValue;
        else if(ObjectGetString(0, "PLine_0", OBJPROP_TEXT) == _Symbol)
            UsedBaseValue = ObjectGetDouble(0, "PLine_0", OBJPROP_PRICE);
        else
            UsedBaseValue = SymbolInfoDouble(_Symbol, SYMBOL_BID);
    }
    if(UsedBaseValue <= 0) return;   // no quote yet, timer retries

    for(int i = 0; i < TotalLines; i++)
    {
        string lineName  = "PLine_" + IntegerToString(i);
        string labelName = "PLabel_" + IntegerToString(i);

        if(ObjectFind(0, lineName) < 0)
            ObjectCreate(0, lineName, OBJ_HLINE, 0, 0, LinePrice(i));
        ObjectSetDouble(0, lineName, OBJPROP_PRICE, LinePrice(i));
        ObjectSetString(0, lineName, OBJPROP_TEXT, _Symbol);
        ObjectSetInteger(0, lineName, OBJPROP_COLOR, LineColor);
        ObjectSetInteger(0, lineName, OBJPROP_WIDTH, LineWidth);
        ObjectSetInteger(0, lineName, OBJPROP_BACK, true);
        ObjectSetInteger(0, lineName, OBJPROP_SELECTABLE, false);
        ObjectSetInteger(0, lineName, OBJPROP_TIMEFRAMES, OBJ_ALL_PERIODS);

        if(ObjectFind(0, labelName) < 0)
            ObjectCreate(0, labelName, OBJ_LABEL, 0, 0, 0);
        ObjectSetString(0, labelName, OBJPROP_TEXT, DoubleToString(LinePrice(i), _Digits));
        ObjectSetString(0, labelName, OBJPROP_FONT, "Arial Bold");
        ObjectSetInteger(0, labelName, OBJPROP_FONTSIZE, FontSize);
        ObjectSetInteger(0, labelName, OBJPROP_COLOR, TextColor);
        ObjectSetInteger(0, labelName, OBJPROP_CORNER, CORNER_RIGHT_UPPER);
        ObjectSetInteger(0, labelName, OBJPROP_ANCHOR, ANCHOR_RIGHT_LOWER);
        ObjectSetInteger(0, labelName, OBJPROP_XDISTANCE, TextDistanceFromRight);
        ObjectSetInteger(0, labelName, OBJPROP_SELECTABLE, false);
        ObjectSetInteger(0, labelName, OBJPROP_TIMEFRAMES, OBJ_NO_PERIODS);
    }
}

void Refresh()
{
    if(!ObjectsIntact())
        BuildObjects();
    if(UsedBaseValue <= 0) return;

    double priceMin = ChartGetDouble(0, CHART_PRICE_MIN, 0);
    double priceMax = ChartGetDouble(0, CHART_PRICE_MAX, 0);
    long   height   = ChartGetInteger(0, CHART_HEIGHT_IN_PIXELS, 0);
    if(priceMax <= priceMin) return; // chart not laid out yet

    for(int i = 0; i < TotalLines; i++)
    {
        string labelName = "PLabel_" + IntegerToString(i);
        double price     = LinePrice(i);

        if(price >= priceMin && price <= priceMax)
        {
            int y = (int)MathRound((priceMax - price) / (priceMax - priceMin) * (height - 1));
            ObjectSetInteger(0, labelName, OBJPROP_YDISTANCE, y - TextOffsetPixels);
            ObjectSetInteger(0, labelName, OBJPROP_TIMEFRAMES, OBJ_ALL_PERIODS);
        }
        else
            ObjectSetInteger(0, labelName, OBJPROP_TIMEFRAMES, OBJ_NO_PERIODS);
    }
    ChartRedraw(0);
}

void DeleteAllObjects()
{
    ObjectsDeleteAll(0, "PLine_");
    ObjectsDeleteAll(0, "PLabel_");
}