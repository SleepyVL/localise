#pragma once

//Times the parts of a drafting round, LLAMA_ROUND_TIMES=N logs them every N rounds. Only for the server loop's thread

#include "ggml.h"
#include "log.h"

#include <cstdint>
#include <cstdlib>

enum round_part
{
    ROUND_LOOP,         //From one round's reply to the next draft
    ROUND_DRAFT_GRAPH,
    ROUND_DRAFT_WAIT,
    ROUND_DRAFT_SAMPLE,
    ROUND_MAIN_PREPARE,
    ROUND_MAIN_GRAPH,
    ROUND_MAIN_WAIT,
    ROUND_CATCH_UP,     //Hands the new states to the draft context
    ROUND_VERIFY,
    ROUND_ROLLBACK,
    ROUND_REPLY,
    ROUND_PARTS
};

struct common_round_times
{
    int     every  = getenv("LLAMA_ROUND_TIMES") ? atoi(getenv("LLAMA_ROUND_TIMES")) : 0;
    int     rounds = 0;
    int64_t last   = 0;
    int64_t us[ROUND_PARTS] = {};

    static common_round_times & get()
    {
        static common_round_times times;
        return times;
    }

    static bool on()
    {
        return get().every > 0;
    }

    static void lap(round_part part)
    {
        common_round_times & t = get();
        if (t.every == 0)
        {
            return;
        }
        const int64_t now = ggml_time_us();
        if (t.last > 0)
        {
            t.us[part] += now - t.last;
        }
        t.last = now;
    }

    static void end_round()
    {
        common_round_times & t = get();
        if (t.every == 0 || ++t.rounds < t.every)
        {
            return;
        }
        double ms[ROUND_PARTS];
        double all = 0;
        for (int i = 0; i < ROUND_PARTS; i++)
        {
            ms[i] = t.us[i]/1000.0/t.rounds;
            all += ms[i];
            t.us[i] = 0;
        }
        LOG_INF("round times: %d rounds, ms a round: total %.2f = loop %.2f, draft graphs %.2f, draft wait %.2f, draft sample %.2f, main prepare %.2f, main graph %.2f, main wait %.2f, catch up %.2f, verify %.2f, rollback %.2f, reply %.2f\n",
            t.rounds, all, ms[ROUND_LOOP], ms[ROUND_DRAFT_GRAPH], ms[ROUND_DRAFT_WAIT], ms[ROUND_DRAFT_SAMPLE], ms[ROUND_MAIN_PREPARE], ms[ROUND_MAIN_GRAPH],
            ms[ROUND_MAIN_WAIT], ms[ROUND_CATCH_UP], ms[ROUND_VERIFY], ms[ROUND_ROLLBACK], ms[ROUND_REPLY]);
        t.rounds = 0;
    }
};
