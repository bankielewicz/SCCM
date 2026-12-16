# What's new in SCCM SQL Triage 1.2.0

[← Quick start](../README.md#start-here) · [Changes in PR #5](https://github.com/bankielewicz/SCCM/pull/5)

## Did ESXi slow down during a site retry?

Try **Investigation → ESXi latency example** offline. Disk latency peaks at **58 ms**. The vertical lines mark two intervals that also contained site retries. Check VM placement and the affected disk before assigning a cause.

![ESXi disk latency chart showing the 25 ms threshold and two retry overlaps](../design/performance.png)

- **Review history.** Compare VM and host counters in **Performance**. Check vMotion events for host changes.
- **Watch live.** Set up [PowerCLI](operator-guide.md#vmware) under **Settings → VMware**, then choose **Investigation → Watch ESXi live**.
- **Save the charts.** Choose **Generate HTML** for an offline report.

## Which SQL instance answered?

In **Investigation → SQL Extended Events**, choose **Verify receiver**. Review the scope and authorize **Run Capture.sql** to create a temporary event session. The tagged control uses your Windows login. If the control is missing, an empty trace is inconclusive.

![Verified SQL receiver and capture approval controls](../design/extended-events.png)

Select **Correlate this capture** to reuse its time window, CSV folder and marker with SCCM logs and vCenter history.

[SQL capture and cleanup](operator-guide.md#extended-events) · [Compare login identities](operator-guide.md#compare-identities)
