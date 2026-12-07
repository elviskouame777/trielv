# Serveur de mises à jour TRIELV — maj.evostudio.fr

L'app TRIELV vérifie les mises à jour en lisant **un seul fichier** :

```
https://maj.evostudio.fr/trielv/latest.json
```

## 1. Mise en place (une seule fois)

Sur ton hébergement `evostudio.fr`, crée le dossier `trielv/` sous `maj.` et
dépose dedans le contenu de ce dossier `serveur/trielv/` :

```
maj.evostudio.fr/trielv/latest.json
maj.evostudio.fr/trielv/TRIELV-1.0.pkg
```

Vérifie ensuite dans un navigateur que ces 2 URL répondent :
- https://maj.evostudio.fr/trielv/latest.json  (doit afficher le JSON)
- https://maj.evostudio.fr/trielv/TRIELV-1.0.pkg  (doit télécharger le .pkg)

> Important : le JSON doit être servi en **HTTPS** (déjà le cas) et idéalement
> avec l'en-tête `Content-Type: application/json`. Évite tout cache long sur
> `latest.json` (ajoute `Cache-Control: no-cache` si possible), sinon les MAJ
> mettront du temps à être vues.

## 2. Format de latest.json

```json
{
  "version": "1.0",
  "url": "https://maj.evostudio.fr/trielv/TRIELV-1.0.pkg",
  "notes": "Texte des nouveautés affiché à l'utilisateur."
}
```

- `version` : numéro de la **dernière** version disponible (ex. `1.1`, `2.0`).
- `url` : lien direct vers le `.pkg` de cette version.
- `notes` : facultatif, affiché dans la fenêtre de mise à jour.

## 3. Publier une nouvelle version (à chaque MAJ)

1. Modifie l'app (`src/main.swift`) si besoin.
2. Construis la nouvelle version, par ex. la 1.1 :
   ```bash
   ./build.sh 1.1
   ```
   → crée `TRIELV-1.1.pkg`.
3. Upload `TRIELV-1.1.pkg` dans `maj.evostudio.fr/trielv/`.
4. Mets à jour `latest.json` :
   ```json
   { "version": "1.1",
     "url": "https://maj.evostudio.fr/trielv/TRIELV-1.1.pkg",
     "notes": "Ce qui a changé en 1.1." }
   ```

C'est tout. Les utilisateurs qui ont une version plus ancienne verront
automatiquement la proposition de mise à jour au prochain lancement
(ou via le bouton « ⟳ Vérifier les MAJ »), téléchargeront le `.pkg` et
l'installeront.

## Notes

- Le `.pkg` n'est **pas signé Apple** (pas de certificat Developer ID).
  À la 1ʳᵉ ouverture, l'utilisateur fait **clic droit → Ouvrir** sur le `.pkg`,
  ou autorise dans *Réglages Système ▸ Confidentialité et sécurité*.
  Pour supprimer cet avertissement, il faut un compte Apple Developer
  (99 $/an) puis signer + notariser le `.pkg` (`productsign` + `notarytool`).
- L'URL vérifiée par l'app est codée dans `src/main.swift` :
  `Updater.feedURL`. Si tu changes de chemin, modifie-la et recompile.
