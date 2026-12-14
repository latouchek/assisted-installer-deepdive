# Cells of the notebook of the project data-exploration (README part 21): a public dataset, pandas, a plot, and the
# result written to the S3 bucket of the project through its connection (variables AWS_* of the workbench).
# No indented block: record.js types the cells line by line, and JupyterLab indents after a colon by itself.
# %%
import pandas as pd
df = pd.read_csv("https://raw.githubusercontent.com/mwaskom/seaborn-data/master/penguins.csv")
df.head()
# %%
df.groupby("species")[["bill_length_mm", "flipper_length_mm", "body_mass_g"]].mean().round(1)
# %%
import matplotlib.pyplot as plt
fig, ax = plt.subplots(figsize=(7, 4))
for species, group in df.groupby("species"): ax.scatter(group.flipper_length_mm, group.body_mass_g, label=species, alpha=0.7)
ax.set_xlabel("flipper length (mm)")
ax.set_ylabel("body mass (g)")
ax.legend()
plt.show()
# %%
import os, boto3
s3 = boto3.client("s3", endpoint_url=os.environ["AWS_S3_ENDPOINT"], region_name=os.environ["AWS_DEFAULT_REGION"])
summary = df.groupby("species").mean(numeric_only=True).round(1)
s3.put_object(Bucket=os.environ["AWS_S3_BUCKET"], Key="penguins/summary.csv", Body=summary.to_csv())
[o["Key"] for o in s3.list_objects_v2(Bucket=os.environ["AWS_S3_BUCKET"])["Contents"]]
