# ==============================================================================
# generate-json.R
#
# Turns the cleaned Outbound dataset into the set of JSON files the browser
# artifact reads. It is the SINGLE home for the analysis logic now: the
# exclusion rules, the Answer-Likelihood score, the Mass-Exclusion scheduling
# and the Campaign-Stats aggregation are all computed here (lifted verbatim
# from the old app.R build_app_data()), so the artifact does no analytics - it
# only displays and filters what this script publishes.
#
# HOW TO CALL IT (the "JSON section" of the clean-data script):
#     source("data/generate-json.R")
#     generate_json(
#       outbound = <your cleaned data frame>,   # <-- the frame that went into $outbound
#       cqs      = <your CQS id vector>,         # <-- the vector that went into $cqs
#       out_dir  = "data"
#     )
#
# The two placeholders are the only things you wire in. Everything below works
# off the SAME column names app.R used (Profile ID, Date of Call, Response, ...),
# so if the cleaned frame fed the old .rds it will feed this unchanged.
#
# Output files (all written into out_dir):
#   meta.json             - build time, latest call date, row/customer counts, flags
#   calls.json.gz         - dated call rows for Call Log + Customer Check (+ Exclusion Reason)
#   full-data.csv.gz      - the complete dataset incl. scheduled rows, for the Download tab
#   priority.json         - the ranked Answer-Likelihood list
#   mass-exclusion.json   - scheduled customers with the 5 rule booleans (toggles applied client-side)
#   customer-index.json.gz- per-Profile-ID flags + reason, for the Customer Check banner
#   campaign-stats.json.gz- per campaign x month x agent count cells (KPIs summed client-side)
#   campaign-daily.json.gz- per campaign x month x agent x date answered counts (success line chart)
# ==============================================================================

suppressMessages({
  library(dplyr)
  library(tidyr)
  library(readr)
  library(jsonlite)
})

# --- small IO helper: write JSON, gzip-ing automatically when path ends in .gz --
.write_json <- function(x, path, ...) {
  js <- jsonlite::toJSON(x, auto_unbox = TRUE, na = "null", dataframe = "rows",
                         POSIXt = "ISO8601", Date = "ISO8601", ...)
  if (grepl("\\.gz$", path)) {
    con <- gzfile(path, "w"); on.exit(close(con))
    writeLines(js, con)
  } else {
    writeLines(js, path)
  }
  invisible(path)
}

generate_json <- function(outbound, cqs, out_dir = "data", built_at = Sys.time()) {

  if (!dir.exists(out_dir)) dir.create(out_dir, recursive = TRUE)
  today <- Sys.Date()

  # ---------------------------------------------------------------------------
  # SHARED PARSE  (mirrors build_app_data(): parse the date ONCE, trim the id)
  # ---------------------------------------------------------------------------
  exclusion_cqs_ids <- trimws(as.character(cqs))

  outbound_data_full <- outbound

  outbound_data_global <- outbound_data_full %>%
    filter(!is.na(`Month of Call`), nzchar(`Month of Call`)) %>%
    mutate(
      call_date = suppressWarnings(
        readr::parse_date(`Date of Call`, format = "%d-%b-%Y", locale = readr::locale("en"))
      ),
      pid_key = trimws(as.character(`Profile ID`))
    )

  latest_call_date <- suppressWarnings(max(outbound_data_global$call_date, na.rm = TRUE))

  # ---------------------------------------------------------------------------
  # EXCLUSION RULES  (parameters + engine, verbatim from app.R)
  # ---------------------------------------------------------------------------
  invalid_number_responses <- c("CANNOT CONNECT TO NUMBER", "INVALID NUMBER")
  answered_responses       <- c("ANSWERED", "ANSWERED BY 3RD", "ANSWERED BY 3RD PERSON",
                                "\u0391NSWERED BY 3RD PERSON")  # last: Greek capital Alpha variant
  not_called_responses     <- c("NOT CALLED", "-")
  vip_campaign_pattern     <- "^VIP Day 10 Avg Dep"
  answered_window_days     <- 30
  vip_unanswered_limit     <- 2
  invalid_from_call_no     <- 3
  followup_campaigns       <- c("GR KYC", "VIP Close Account")

  exclusion_labels <- c(
    cqs       = "CQS data cleansing",
    blacklist = "Black List: YES",
    invalid   = "Invalid number",
    vip_unans = "Multiple Unanswered calls in VIP lists",
    answered  = paste0("Successful communication in last ", answered_window_days, " days")
  )

  compute_exclusion_flags <- function(df, cqs_ids = exclusion_cqs_ids) {
    if (!"call_date" %in% names(df))
      df <- df %>% mutate(call_date = suppressWarnings(
        readr::parse_date(`Date of Call`, "%d-%b-%Y", locale = readr::locale("en"))))
    if (!"pid_key" %in% names(df))
      df <- df %>% mutate(pid_key = trimws(as.character(`Profile ID`)))

    base <- df %>%
      transmute(
        pid   = pid_key,
        camp  = trimws(as.character(Campaign)),
        month = as.character(`Month of Call`),
        date  = call_date,
        time  = as.character(`Time of Call`),
        resp  = toupper(trimws(as.character(Response))),
        resp2 = toupper(trimws(as.character(`Response 2nd attempt`))),
        bl    = toupper(trimws(as.character(`Account Manager(VIP) / Black List`)))
      )

    r_invalid <- base %>%
      add_count(pid, name = ".n_calls") %>%
      filter(.n_calls >= invalid_from_call_no) %>%
      select(-.n_calls) %>%
      arrange(pid, date, time) %>%
      group_by(pid) %>%
      mutate(call_no = row_number()) %>%
      summarise(
        invalid = any(call_no >= invalid_from_call_no & resp %in% invalid_number_responses),
        .groups = "drop"
      )

    r_blacklist <- base %>%
      filter(bl %in% c("YES", "NO")) %>%
      arrange(pid, !is.na(date), date, time) %>%
      group_by(pid) %>%
      summarise(blacklist = last(bl) == "YES", .groups = "drop")

    r_vip <- base %>%
      filter(grepl(vip_campaign_pattern, camp), resp == "UNANSWERED") %>%
      count(pid, camp, month, name = "n_unans") %>%
      group_by(pid) %>%
      summarise(vip_unans = any(n_unans > vip_unanswered_limit), .groups = "drop")

    window_start <- today - answered_window_days

    flags <- base %>%
      group_by(pid) %>%
      summarise(
        answered = any(!is.na(date) & date >= window_start & date <= today &
                         (resp %in% answered_responses | resp2 %in% answered_responses)),
        .groups = "drop"
      ) %>%
      left_join(r_blacklist, by = "pid") %>%
      left_join(r_invalid,   by = "pid") %>%
      left_join(r_vip,       by = "pid") %>%
      mutate(
        cqs       = pid %in% cqs_ids,
        blacklist = coalesce(blacklist, FALSE),
        invalid   = coalesce(invalid, FALSE),
        vip_unans = coalesce(vip_unans, FALSE)
      ) %>%
      select(pid, cqs, blacklist, invalid, vip_unans, answered)

    flags
  }

  reason_from_cols <- function(cqs, blacklist, invalid, vip_unans, answered) {
    cols <- list(cqs = cqs, blacklist = blacklist, invalid = invalid,
                 vip_unans = vip_unans, answered = answered)
    reason <- rep("", length(cqs))
    for (k in names(exclusion_labels)) {
      hit <- cols[[k]]; lab <- exclusion_labels[[k]]
      reason <- ifelse(hit & nzchar(reason), paste0(reason, "; ", lab),
                       ifelse(hit, lab, reason))
    }
    reason
  }

  # Rule 5 applied to a known (pid, campaign) row - global cooldown with the
  # follow-up-campaign exception. Lookups built once over the 30-day window.
  .al_window <- outbound_data_global %>%
    mutate(
      .r1 = toupper(trimws(as.character(Response))),
      .r2 = toupper(trimws(as.character(`Response 2nd attempt`)))
    ) %>%
    filter(!is.na(call_date),
           call_date >= (today - answered_window_days),
           call_date <= today,
           .r1 %in% answered_responses | .r2 %in% answered_responses)
  answered_any_pids  <- unique(.al_window$pid_key)
  answered_camp_keys <- unique(paste(.al_window$pid_key,
                                     trimws(as.character(.al_window$Campaign)), sep = "\u0001"))

  cooldown_blocks <- function(pids, camps) {
    pids  <- trimws(as.character(pids)); camps <- trimws(as.character(camps))
    is_fu <- camps %in% followup_campaigns
    same  <- paste(pids, camps, sep = "\u0001") %in% answered_camp_keys
    anyA  <- pids %in% answered_any_pids
    ifelse(is_fu, same, anyA)
  }

  # Per-customer flags reused by several outputs below.
  all_flags <- compute_exclusion_flags(outbound_data_global)

  # ---------------------------------------------------------------------------
  # MASS EXCLUSION  (scheduled customers)  - app.R logic
  # ---------------------------------------------------------------------------
  mass_has_cols <- all(c("Source Tab", "Sheet Row") %in% names(outbound_data_full))

  if (mass_has_cols) {
    scheduled_customers <- outbound_data_full %>%
      mutate(
        .cd     = suppressWarnings(readr::parse_date(`Date of Call`, "%d-%b-%Y",
                                                     locale = readr::locale("en"))),
        .sr     = suppressWarnings(as.integer(`Sheet Row`)),
        pid_key = trimws(as.character(`Profile ID`))
      ) %>%
      group_by(`Source Tab`) %>%
      mutate(.cutoff = suppressWarnings(max(.sr[!is.na(.cd)]))) %>%
      ungroup() %>%
      mutate(.cutoff = ifelse(is.infinite(.cutoff), 0L, .cutoff)) %>%
      filter(
        (!is.na(.cd) & .cd >= today) |
          (is.na(.cd) & !is.na(.sr) & .sr > .cutoff)
      ) %>%
      distinct(Campaign, pid_key, Username, .keep_all = TRUE) %>%
      left_join(all_flags, by = c("pid_key" = "pid")) %>%
      mutate(
        cqs       = pid_key %in% exclusion_cqs_ids,
        blacklist = coalesce(blacklist, FALSE),
        invalid   = coalesce(invalid, FALSE),
        vip_unans = coalesce(vip_unans, FALSE),
        answered  = cooldown_blocks(pid_key, Campaign)
      )
  } else {
    scheduled_customers <- tibble()
  }

  # ---------------------------------------------------------------------------
  # ANSWER LIKELIHOOD  (empirical-Bayes score)  - app.R logic
  # ---------------------------------------------------------------------------
  al_alpha <- 3; al_halflife <- 75; al_invalid_factor <- 0.25
  al_beta  <- 50; al_seg_beta <- 30

  al_hist <- outbound_data_global %>%
    transmute(
      pid      = pid_key,
      camp     = trimws(as.character(Campaign)),
      type     = toupper(trimws(as.character(Type))),
      vip      = toupper(trimws(as.character(`VIP Category`))),
      date     = call_date,
      placed   = !toupper(trimws(Response)) %in% not_called_responses,
      answered = toupper(trimws(Response)) %in% answered_responses |
        toupper(trimws(`Response 2nd attempt`)) %in% answered_responses,
      invalid  = toupper(trimws(Response)) %in% invalid_number_responses |
        toupper(trimws(`Response 2nd attempt`)) %in% invalid_number_responses
    ) %>%
    filter(placed, !is.na(date))

  al_global_rate <- if (nrow(al_hist) > 0) mean(al_hist$answered) else 0.5

  al_campaign_base <- al_hist %>%
    group_by(camp) %>%
    summarise(n = n(), r = mean(answered), .groups = "drop") %>%
    mutate(base = (r * n + al_beta * al_global_rate) / (n + al_beta))

  al_segment_base <- al_hist %>%
    group_by(camp, type, vip) %>%
    summarise(n = n(), r = mean(answered), .groups = "drop") %>%
    left_join(select(al_campaign_base, camp, cbase = base), by = "camp") %>%
    mutate(
      cbase = coalesce(cbase, al_global_rate),
      base  = (r * n + al_seg_beta * cbase) / (n + al_seg_beta),
      seg   = paste(camp, type, vip, sep = "|")
    )

  al_base_for <- function(camp, type, vip) {
    cc <- trimws(as.character(camp)); tt <- toupper(trimws(as.character(type)))
    vv <- toupper(trimws(as.character(vip)))
    s  <- al_segment_base$base[match(paste(cc, tt, vv, sep = "|"), al_segment_base$seg)]
    cb <- al_campaign_base$base[match(cc, al_campaign_base$camp)]; cb[is.na(cb)] <- al_global_rate
    s[is.na(s)] <- cb[is.na(s)]
    s
  }

  al_cust <- al_hist %>%
    mutate(w = 0.5 ^ (as.numeric(today - date) / al_halflife)) %>%
    arrange(pid, date) %>%
    group_by(pid) %>%
    summarise(
      n_calls      = n(),
      n_answered   = sum(answered),
      calls_w      = sum(w),
      ans_w        = sum(w * answered),
      last_answer  = if (any(answered)) max(date[answered]) else as.Date(NA),
      last_invalid = dplyr::last(invalid),
      .groups = "drop"
    )

  if (mass_has_cols && nrow(scheduled_customers) > 0) {
    priority_table_full <- scheduled_customers %>%
      filter(!(cqs | blacklist | invalid | vip_unans | answered)) %>%
      left_join(al_cust, by = c("pid_key" = "pid")) %>%
      mutate(
        n_calls    = coalesce(n_calls, 0L),
        n_answered = coalesce(n_answered, 0L),
        calls_w    = coalesce(calls_w, 0),
        ans_w      = coalesce(ans_w, 0),
        base       = al_base_for(Campaign, Type, `VIP Category`),
        score      = (ans_w + al_alpha * base) / (calls_w + al_alpha),
        score      = ifelse(coalesce(last_invalid, FALSE), score * al_invalid_factor, score)
      ) %>%
      arrange(desc(score)) %>%
      transmute(
        `Profile ID`        = pid_key,
        `Username`          = Username,
        `Campaign`          = Campaign,
        `Answer Likelihood` = round(100 * score),
        `Past Calls`        = n_calls,
        `Past Answered`     = n_answered,
        `Days Since Answer` = ifelse(is.finite(last_answer), as.integer(today - last_answer), NA_integer_),
        `Campaign Base`     = paste0(round(100 * base), "%"),
        `Invalid #`         = ifelse(coalesce(last_invalid, FALSE), "yes", "")
      )
  } else {
    priority_table_full <- tibble()
  }

  # ---------------------------------------------------------------------------
  # CALL LOG rows (dated) with a per-row campaign-aware Exclusion Reason
  # ---------------------------------------------------------------------------
  call_log <- outbound_data_global %>%
    left_join(all_flags, by = c("pid_key" = "pid")) %>%
    mutate(
      cqs       = coalesce(cqs, FALSE),
      blacklist = coalesce(blacklist, FALSE),
      invalid   = coalesce(invalid, FALSE),
      vip_unans = coalesce(vip_unans, FALSE),
      answered  = cooldown_blocks(pid_key, Campaign),
      `Exclusion Reason` = reason_from_cols(cqs, blacklist, invalid, vip_unans, answered),
      `Date of Call` = call_date          # real Date -> ISO in JSON, sorts correctly
    ) %>%
    select(-cqs, -blacklist, -invalid, -vip_unans, -answered, -call_date)

  # ---------------------------------------------------------------------------
  # CAMPAIGN STATS  - pre-aggregated so the artifact sums cells & computes rates
  #   grain: Campaign x Month of Call x Agent. Every KPI is a count ratio, and
  #   counts sum across the selected cells, so the dashboard reproduces exactly.
  # ---------------------------------------------------------------------------
  cs_base <- outbound_data_global %>%
    transmute(
      camp   = Campaign,
      month  = `Month of Call`,
      agent  = Agent,
      gender = toupper(trimws(as.character(`Agent's Gender`))),
      resp   = trimws(as.character(Response)),
      resp2  = trimws(as.character(`Response 2nd attempt`)),
      att    = as.character(Attitude),
      att2   = as.character(`Attitude 2nd attempt`),
      date   = call_date
    ) %>%
    mutate(
      # NB: the row-level flag is `is_placed`, NOT `placed`. If it were named
      # `placed`, the summarise below (which outputs a column also called
      # `placed = sum(placed)`) would shadow it: every later `sum(placed & ...)`
      # would see the scalar count instead of the row vector, so `placed &`
      # collapses to TRUE and the gender denominators silently count M/F over
      # ALL rows incl. not-called ones. Keeping the names distinct avoids that.
      is_placed = !resp %in% not_called_responses,
      ans1      = resp %in% answered_responses,
      unans     = resp == "UNANSWERED",
      ans12     = resp %in% answered_responses | resp2 %in% answered_responses,
      recalled  = !resp2 %in% not_called_responses,
      ans2      = resp2 %in% answered_responses,
      eff_att   = ifelse(att != "-", att, att2)
    )

  campaign_stats <- cs_base %>%
    group_by(camp, month, agent) %>%
    summarise(
      placed      = sum(is_placed),
      answered1   = sum(is_placed & ans1),
      unanswered  = sum(is_placed & unans),
      m_placed    = sum(is_placed & gender == "M"),
      m_answered  = sum(is_placed & gender == "M" & ans12),
      f_placed    = sum(is_placed & gender == "F"),
      f_answered  = sum(is_placed & gender == "F" & ans12),
      recalled    = sum(recalled),
      answered2   = sum(ans2),
      att_positive = sum(eff_att == "Positive"),
      att_negative = sum(eff_att == "Negative"),
      att_neutral  = sum(eff_att == "Neutral"),
      att_callback = sum(eff_att == "Callback"),
      .groups = "drop"
    )

  # Daily "Successful Communications" series: answered (1st OR 2nd) per day,
  # same grain so it filters identically. Date as ISO string.
  campaign_daily <- cs_base %>%
    filter(ans12, !is.na(date)) %>%
    count(camp, month, agent, date, name = "answered") %>%
    arrange(date)

  # ---------------------------------------------------------------------------
  # CUSTOMER INDEX  - per Profile ID flags + reason, for the Customer Check banner
  # ---------------------------------------------------------------------------
  customer_index <- all_flags %>%
    mutate(reason = reason_from_cols(cqs, blacklist, invalid, vip_unans, answered)) %>%
    rename(`Profile ID` = pid)

  # ---------------------------------------------------------------------------
  # META
  # ---------------------------------------------------------------------------
  meta <- list(
    built_at         = format(as.POSIXct(built_at), "%Y-%m-%dT%H:%M:%S%z"),
    generated_at     = format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z"),
    latest_call_date = if (is.finite(latest_call_date)) format(latest_call_date, "%Y-%m-%d") else NA,
    n_rows_full      = nrow(outbound_data_full),
    n_rows_dated     = nrow(outbound_data_global),
    n_customers      = nrow(customer_index),
    mass_available   = mass_has_cols,
    n_scheduled      = if (mass_has_cols) nrow(distinct(scheduled_customers, Campaign, pid_key)) else 0L,
    n_priority       = nrow(priority_table_full)
  )

  # ---------------------------------------------------------------------------
  # WRITE EVERYTHING
  # ---------------------------------------------------------------------------
  .write_json(meta,                file.path(out_dir, "meta.json"))
  .write_json(call_log,            file.path(out_dir, "calls.json.gz"))
  .write_json(priority_table_full, file.path(out_dir, "priority.json"))
  .write_json(
    if (mass_has_cols && nrow(scheduled_customers) > 0)
      scheduled_customers %>%
        transmute(`Profile ID` = pid_key, Username, Campaign,
                  cqs, blacklist, invalid, vip_unans, answered)
    else tibble(),
    file.path(out_dir, "mass-exclusion.json")
  )
  .write_json(customer_index, file.path(out_dir, "customer-index.json.gz"))
  .write_json(campaign_stats, file.path(out_dir, "campaign-stats.json.gz"))
  .write_json(campaign_daily, file.path(out_dir, "campaign-daily.json.gz"))

  # Full dataset for the Download tab - CSV is smaller than JSON here and readr
  # gzips automatically from the .gz suffix.
  readr::write_csv(outbound_data_full, file.path(out_dir, "full-data.csv.gz"), na = "")

  message("generate_json(): wrote ",
          length(list.files(out_dir, pattern = "\\.(json|gz)$")),
          " files to '", out_dir, "'.")
  invisible(meta)
}
