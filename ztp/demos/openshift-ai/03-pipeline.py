# Cells of the notebook of the project pipelines-demo (README part 21): a Kubeflow pipeline written in Python, sent to
# the pipeline server of the project from the workbench. The workbench authenticates with the token of its service
# account, allowed by the RoleBinding of prepare.sh. Functions on one line: record.js types the cells line by line.
# %%
from kfp import dsl, compiler, Client

@dsl.component(base_image="registry.access.redhat.com/ubi9/python-312")
def squares(n: int) -> list: return [i * i for i in range(n)]

@dsl.component(base_image="registry.access.redhat.com/ubi9/python-312")
def total(numbers: list) -> int: print("sum of the squares:", sum(numbers)); return sum(numbers)

@dsl.pipeline(name="sum-of-squares")
def sum_of_squares(n: int = 10): total(numbers=squares(n=n).output)

compiler.Compiler().compile(sum_of_squares, "sum-of-squares.yaml")
# %%
sa = "/var/run/secrets/kubernetes.io/serviceaccount"
client = Client(host="https://ds-pipeline-dspa.pipelines-demo.svc:8443",
                existing_token=open(f"{sa}/token").read(), ssl_ca_cert=f"{sa}/service-ca.crt")
run = client.create_run_from_pipeline_func(sum_of_squares, arguments={"n": 10}, experiment_name="demo")
print("run", run.run_id, "submitted: see it in the dashboard, Develop & train > Pipelines > Runs")
