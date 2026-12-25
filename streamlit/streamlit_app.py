"""
NYC Road Safety dashboard (Streamlit in Snowflake).

Deploy: Snowsight > Projects > Streamlit > + Streamlit App (or a Streamlit app in
  Workspaces), query warehouse ROAD_SAFETY_WH, role SYSADMIN. Replace the sample
  code with this file and click Run. Works on both the warehouse runtime and the
  newer container runtime (needs snowflake-snowpark-python and altair installed).
All queries go through Snowpark DataFrames, so filters are never pasted into SQL strings.
"""

import altair as alt
import pandas as pd
import streamlit as st
from snowflake.snowpark import functions as F

DB = "ROAD_SAFETY.ANALYTICS"
DAY_ORDER = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
ROAD_USERS = {
    "All road users": ("PERSONS_INJURED", "PERSONS_KILLED"),
    "Pedestrians": ("PEDESTRIANS_INJURED", "PEDESTRIANS_KILLED"),
    "Cyclists": ("CYCLISTS_INJURED", "CYCLISTS_KILLED"),
    "Motorists": ("MOTORISTS_INJURED", "MOTORISTS_KILLED"),
}

st.set_page_config(page_title="NYC Road Safety", layout="wide")


def get_session():
    """Warehouse runtime provides an active session; container runtime uses st.connection."""
    try:
        from snowflake.snowpark.context import get_active_session
        return get_active_session()
    except Exception:
        return st.connection("snowflake").session()


session = get_session()


# --------------------------------------------------------------------------
# Data access (cached for 10 minutes per filter combination)
# --------------------------------------------------------------------------

def crashes(years: tuple, boroughs: tuple):
    df = session.table(f"{DB}.FCT_CRASHES").filter(F.col("CRASH_YEAR").between(years[0], years[1]))
    if boroughs:
        df = df.filter(F.col("BOROUGH").in_(list(boroughs)))
    return df


@st.cache_data(ttl=600)
def filter_options():
    years = session.table(f"{DB}.FCT_CRASHES").agg(
        F.min("CRASH_YEAR").alias("MIN_Y"), F.max("CRASH_YEAR").alias("MAX_Y")
    ).to_pandas()
    boroughs = (
        session.table(f"{DB}.FCT_CRASHES").filter(F.col("BOROUGH").is_not_null())
        .select("BOROUGH").distinct().sort("BOROUGH").to_pandas()["BOROUGH"].tolist()
    )
    return int(years["MIN_Y"][0]), int(years["MAX_Y"][0]), boroughs


@st.cache_data(ttl=600)
def kpis(years, boroughs, injured_col, killed_col):
    return crashes(years, boroughs).agg(
        F.count(F.col("COLLISION_ID")).alias("CRASHES"),
        F.sum(F.col(injured_col)).alias("INJURED"),
        F.sum(F.col(killed_col)).alias("KILLED"),
        F.sum(F.iff(F.col("IS_FATAL_CRASH"), 1, 0)).alias("FATAL_CRASHES"),
    ).to_pandas()


@st.cache_data(ttl=600)
def monthly(years, boroughs, injured_col, killed_col):
    return (
        crashes(years, boroughs)
        .group_by("CRASH_MONTH")
        .agg(F.sum(F.col(injured_col)).alias("INJURED"), F.sum(F.col(killed_col)).alias("KILLED"))
        .sort("CRASH_MONTH")
        .to_pandas()
    )


@st.cache_data(ttl=600)
def hour_by_day(years, boroughs):
    df = (
        crashes(years, boroughs)
        .filter(F.col("CRASH_HOUR").is_not_null() & F.col("IS_INJURY_CRASH"))
        .group_by("DAY_NAME", "CRASH_HOUR")
        .agg(F.count(F.col("COLLISION_ID")).alias("INJURY_CRASHES"))
        .to_pandas()
    )
    return df


@st.cache_data(ttl=600)
def severity_by_hour(years, boroughs):
    return (
        crashes(years, boroughs)
        .filter(F.col("CRASH_HOUR").is_not_null())
        .group_by("CRASH_HOUR")
        .agg(
            F.count(F.col("COLLISION_ID")).alias("CRASHES"),
            F.sum(F.iff(F.col("IS_FATAL_CRASH"), 1, 0)).alias("FATAL_CRASHES"),
        )
        .with_column("FATAL_PER_1000", F.col("FATAL_CRASHES") * 1000 / F.col("CRASHES"))
        .sort("CRASH_HOUR")
        .to_pandas()
    )


@st.cache_data(ttl=600)
def factor_groups(years, boroughs):
    bridge = session.table(f"{DB}.BRIDGE_CRASH_FACTOR_GROUP")
    c = crashes(years, boroughs).select("COLLISION_ID", "IS_INJURY_CRASH", "IS_FATAL_CRASH")
    return (
        bridge.join(c, "COLLISION_ID")
        .group_by("FACTOR_GROUP")
        .agg(
            F.count(F.col("COLLISION_ID")).alias("CRASHES"),
            F.sum(F.iff(F.col("IS_INJURY_CRASH"), 1, 0)).alias("INJURY_CRASHES"),
            F.sum(F.iff(F.col("IS_FATAL_CRASH"), 1, 0)).alias("FATAL_CRASHES"),
        )
        .sort(F.col("INJURY_CRASHES").desc())
        .to_pandas()
    )


@st.cache_data(ttl=600)
def hotspots(boroughs, limit):
    df = session.table(f"{DB}.HOTSPOT_PRIORITY")
    if boroughs:
        df = df.filter(F.col("BOROUGH").in_(list(boroughs)))
    return df.sort("PRIORITY_RANK").limit(limit).to_pandas()


# --------------------------------------------------------------------------
# Layout
# --------------------------------------------------------------------------

st.title("Where NYC streets hurt people")
st.caption(
    "NYPD-reported motor vehicle collisions (NYC Open Data). "
    "Built on Snowflake: SQL pipeline + Snowpark Empirical Bayes hotspot model."
)

min_y, max_y, all_boroughs = filter_options()
with st.sidebar:
    st.header("Filters")
    years = st.slider("Years", min_y, max_y, (max(min_y, max_y - 3), max_y))
    boroughs = tuple(st.multiselect("Boroughs (empty = all)", all_boroughs))
    road_user = st.radio("Who was hurt", list(ROAD_USERS.keys()))
    st.caption("The latest year is usually partial and data for recent weeks is still being added.")

injured_col, killed_col = ROAD_USERS[road_user]

def as_int(value) -> int:
    return int(value) if pd.notna(value) else 0


k = kpis(years, boroughs, injured_col, killed_col).iloc[0]
n_crashes = as_int(k["CRASHES"])
c1, c2, c3, c4 = st.columns(4)
c1.metric("Crashes", f"{n_crashes:,}")
c2.metric(f"Injured ({road_user.lower()})", f"{as_int(k['INJURED']):,}")
c3.metric(f"Killed ({road_user.lower()})", f"{as_int(k['KILLED']):,}")
c4.metric("Fatal crashes per 1,000", f"{1000 * as_int(k['FATAL_CRASHES']) / max(n_crashes, 1):.2f}")

tab_trend, tab_when, tab_why, tab_where = st.tabs(["Trend", "When", "Why", "Where to act"])

with tab_trend:
    m = monthly(years, boroughs, injured_col, killed_col)
    m["CRASH_MONTH"] = pd.to_datetime(m["CRASH_MONTH"])
    left, right = st.columns(2)
    left.subheader("People injured per month")
    left.altair_chart(
        alt.Chart(m).mark_line(point=False).encode(
            x=alt.X("CRASH_MONTH:T", title=None),
            y=alt.Y("INJURED:Q", title="Injured"),
            tooltip=[alt.Tooltip("CRASH_MONTH:T", format="%b %Y"), "INJURED:Q"],
        ),
        use_container_width=True,
    )
    right.subheader("People killed per month")
    right.altair_chart(
        alt.Chart(m).mark_bar().encode(
            x=alt.X("CRASH_MONTH:T", title=None),
            y=alt.Y("KILLED:Q", title="Killed"),
            tooltip=[alt.Tooltip("CRASH_MONTH:T", format="%b %Y"), "KILLED:Q"],
        ),
        use_container_width=True,
    )

with tab_when:
    st.subheader("Injury crashes by hour and day of week")
    h = hour_by_day(years, boroughs)
    st.altair_chart(
        alt.Chart(h).mark_rect().encode(
            x=alt.X("CRASH_HOUR:O", title="Hour of day"),
            y=alt.Y("DAY_NAME:N", sort=DAY_ORDER, title=None),
            color=alt.Color("INJURY_CRASHES:Q", title="Injury crashes", scale=alt.Scale(scheme="oranges")),
            tooltip=["DAY_NAME", "CRASH_HOUR", "INJURY_CRASHES"],
        ).properties(height=260),
        use_container_width=True,
    )
    st.subheader("Fewer crashes at night, but are they deadlier?")
    s = severity_by_hour(years, boroughs)
    st.altair_chart(
        alt.Chart(s).mark_bar().encode(
            x=alt.X("CRASH_HOUR:O", title="Hour of day"),
            y=alt.Y("FATAL_PER_1000:Q", title="Fatal crashes per 1,000 crashes"),
            tooltip=["CRASH_HOUR", "CRASHES", "FATAL_CRASHES", alt.Tooltip("FATAL_PER_1000:Q", format=".2f")],
        ),
        use_container_width=True,
    )
    st.caption("00:00 may be inflated: some reports record an unknown time as midnight.")

with tab_why:
    st.subheader("Contributing factors cited by police")
    f = factor_groups(years, boroughs)
    measure = st.radio("Rank by", ["INJURY_CRASHES", "FATAL_CRASHES", "CRASHES"], horizontal=True)
    st.altair_chart(
        alt.Chart(f).mark_bar().encode(
            x=alt.X(f"{measure}:Q", title=measure.replace("_", " ").title()),
            y=alt.Y("FACTOR_GROUP:N", sort="-x", title=None),
            tooltip=["FACTOR_GROUP", "CRASHES", "INJURY_CRASHES", "FATAL_CRASHES"],
        ),
        use_container_width=True,
    )
    st.caption(
        "A crash can cite several factor groups, so it is counted once in each. "
        "'Unspecified' factors are excluded."
    )

with tab_where:
    st.subheader("Priority locations for safety intervention")
    st.markdown(
        "Each point is a ~0.1 km² hexagon ranked by an **Empirical Bayes** model that separates "
        "persistently dangerous places from ones that just had an unlucky year. "
        "The ranking uses the last 36 complete months and ignores the year filter."
    )
    n = st.select_slider("Show top", options=[25, 50, 100, 250], value=50)
    try:
        hs = hotspots(boroughs, n)
    except Exception:
        st.warning("HOTSPOT_PRIORITY not found. Run python/risk_score.py first.")
        hs = pd.DataFrame()
    if not hs.empty:
        st.map(hs.rename(columns={"CELL_LAT": "LAT", "CELL_LON": "LON"})[["LAT", "LON"]])
        st.dataframe(
            hs[["PRIORITY_RANK", "PRIORITY_TIER", "TOP_LOCATION", "BOROUGH", "INJURY_CRASHES",
                "VRU_INJURED", "KILLED", "EB_VRU_INJURED", "TREND_RATIO", "PRIORITY_SCORE"]],
            hide_index=True,
            use_container_width=True,
        )
        st.caption(
            "VRU = vulnerable road users (pedestrians and cyclists). "
            "TREND_RATIO > 1 means more injury crashes in the last 12 months than the 12 before."
        )

with st.expander("About the data and method"):
    st.markdown(
        """
- **Source:** NYC Open Data, *Motor Vehicle Collisions - Crashes* (NYPD MV-104AN reports).
- **Cleaning:** de-duplicated on collision ID; coordinates outside NYC treated as missing;
  missing boroughs filled from the most common borough in the same H3 cell (flagged in `BOROUGH_SOURCE`).
- **Limitations:** police-reported crashes only; no traffic volumes, so rates are per crash or per
  resident, not per mile driven; contributing factors are an officer's judgment at the scene.
        """
    )
