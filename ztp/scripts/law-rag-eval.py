#!/usr/bin/env python3
"""Retrieval evaluation of the legal knowledge base (docs/law-rag-api.md).

Questions in plain French, each with the article that answers it; for each question, the rank of that article among
the first 10 results of the vector store. Prints top-1, top-5 and the mean reciprocal rank (MRR@10). No LLM: only
the embedding model and the vector store.

Run it where the OGX server is reachable: in the workbench of the project (LAW_OGX_URL is set), or on a host with
    oc -n rag-demo port-forward svc/law-ogx-service 18321:8321 &
    LAW_OGX_URL=http://localhost:18321 python3 scripts/law-rag-eval.py [--filter] [store]

--filter restricts each question to its code (an attribute filter), as an application would when the user chooses
the code.
"""
import os
import sys

import requests

OGX = os.environ.get("LAW_OGX_URL", "http://law-ogx-service.rag-demo.svc.cluster.local:8321") + "/v1"
FILTER = "--filter" in sys.argv
ARGS = [a for a in sys.argv[1:] if a != "--filter"]
STORE_NAME = ARGS[0] if ARGS else "codes-juridiques"

CRPA = "Code des relations entre le public et l'administration"
EVAL = [
    (CRPA, "L231-4", "Quel est le délai au terme duquel le silence de l'administration vaut décision de rejet ?"),
    (CRPA, "L231-1", "Le silence gardé pendant deux mois par l'administration vaut-il acceptation ?"),
    (CRPA, "L311-1", "Qui a le droit d'accéder aux documents administratifs ?"),
    (CRPA, "L211-2", "Quelles décisions administratives défavorables doivent être motivées ?"),
    (CRPA, "L242-1", "Dans quel délai l'administration peut-elle retirer une décision créatrice de droits ?"),
    (CRPA, "L112-8", "Peut-on saisir l'administration par voie électronique ?"),
    (CRPA, "L112-3", "L'administration doit-elle envoyer un accusé de réception d'une demande ?"),
    (CRPA, "L340-1", "Quel est le rôle de la commission d'accès aux documents administratifs ?"),
    (CRPA, "L114-2", "Une administration incompétente doit-elle transmettre la demande à l'autorité compétente ?"),
    (CRPA, "L123-1", "Le droit à l'erreur : une sanction peut-elle être infligée pour une première erreur de bonne foi ?"),
    ("Code électoral", "L2", "Quel est l'âge minimum pour être électeur ?"),
    ("Code de la sécurité intérieure", "L252-1",
     "Qui autorise l'installation d'un système de vidéoprotection sur la voie publique ?"),
    ("Code civil", "414", "À quel âge la majorité est-elle fixée ?"),
    ("Code civil", "143", "Le mariage peut-il être contracté par deux personnes de même sexe ?"),
    ("Code pénal", "111-4", "La loi pénale peut-elle être interprétée de manière extensive ?"),
    ("Code pénal", "221-1", "Quelle est la peine encourue pour un meurtre ?"),
    ("Code de procédure pénale", "63", "Quelle est la durée maximale initiale d'une garde à vue ?"),
    ("Code de justice administrative", "R421-1", "Quel est le délai pour former un recours devant le tribunal administratif ?"),
    ("Code général des collectivités territoriales", "L2121-29",
     "Qui règle par ses délibérations les affaires de la commune ?"),
    ("Code de la route", "L234-1", "Quelles sont les sanctions pour la conduite sous l'empire d'un état alcoolique ?"),
]


def main():
    store = next(s["id"] for s in requests.get(f"{OGX}/vector_stores", timeout=60).json()["data"]
                 if s["name"] == STORE_NAME)
    ranks = []
    for code, expected, question in EVAL:
        results = requests.post(f"{OGX}/vector_stores/{store}/search", timeout=120,
                                json={"query": question, "max_num_results": 10,
                                      **({"filters": {"type": "eq", "key": "code", "value": code}} if FILTER else {})}
                                ).json()["data"]
        hits = [(r["attributes"].get("code"), r["attributes"].get("num")) for r in results]
        rank = hits.index((code, expected)) + 1 if (code, expected) in hits else None
        ranks.append(rank)
        first = f"{hits[0][1]} ({hits[0][0][:30]})" if hits else "-"
        print(f"{'ok' if rank == 1 else ('~ ' if rank else 'KO')}  rank {rank or '-':>2}  {code[:34]:34} {expected:9} first: {first}")
    n = len(ranks)
    top1 = sum(1 for r in ranks if r == 1)
    top5 = sum(1 for r in ranks if r and r <= 5)
    mrr = sum(1 / r for r in ranks if r) / n
    print(f"\n{STORE_NAME}{' (filtered by code)' if FILTER else ''}: top-1 {top1}/{n}, top-5 {top5}/{n}, MRR@10 {mrr:.2f}")


if __name__ == "__main__":
    main()
